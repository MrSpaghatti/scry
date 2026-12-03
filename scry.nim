# scry — a local Perplexity-style answer engine.
#
# Pipeline:  RustXNG (search + page text)  ->  LLM rerank  ->  LLM synth w/ citations
#
# Usage:
#   scry "how do I install rocm on gfx1201"
#   scry --n 8 --sources "question"
#
# Env:
#   RUSTXNG_URL          SearXNG/RustXNG JSON endpoint (default http://localhost:8899)
#   OPENROUTER_API_KEY   (falls back to ./.env, then ~/.config/scry/.env)
#   SCRY_RERANK_MODEL default openai/gpt-oss-20b
#   SCRY_SYNTH_MODEL  default google/gemini-3-flash-preview
#   SCRY_DEBUG=1      print stage timings to stderr

import std/[httpclient, json, os, strutils, times, sequtils, uri]

const
  DefSearchUrl = "http://localhost:8899"
  DefRerank    = "meta-llama/llama-3.1-8b-instruct"
  DefSynth     = "google/gemini-3-flash-preview"
  OrUrl        = "https://openrouter.ai/api/v1/chat/completions"
  UA           = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
  MaxPageChars = 6000
  MaxSources   = 5

var debugMode = false

proc dbg(msg: string) =
  if debugMode: stderr.writeLine("[scry] " & msg)

proc envOr(key, dflt: string): string =
  let v = getEnv(key)
  if v.len > 0: v else: dflt

proc readDotEnv(path, key: string): string =
  if not fileExists(path): return ""
  for line in lines(path):
    let s = line.strip()
    if s.startsWith(key & "="):
      var v = s[(key.len + 1) .. ^1].strip()
      if v.len >= 2 and ((v[0] == '"' and v[^1] == '"') or (v[0] == '\'' and v[^1] == '\'')):
        v = v[1 .. ^2]
      return v
  return ""

proc apiKey(): string =
  result = getEnv("OPENROUTER_API_KEY")
  if result.len == 0:
    result = readDotEnv(".env", "OPENROUTER_API_KEY")
  if result.len == 0:
    result = readDotEnv(getHomeDir() / ".config" / "scry" / ".env", "OPENROUTER_API_KEY")
  if result.len == 0:
    quit("scry: OPENROUTER_API_KEY not set (export it or put it in ./.env)", 2)

proc collapse(s: string): string =
  result = newStringOfCap(s.len)
  var lastSpace = false
  for ch in s:
    if ch in {' ', '\t', '\n', '\r'}:
      if not lastSpace: result.add ' '
      lastSpace = true
    else:
      result.add ch
      lastSpace = false

proc stripHtml(s: string): string =
  let low = s.toLowerAscii()
  var body = newStringOfCap(s.len)
  var i = 0
  var inTag = false
  while i < s.len:
    if not inTag and low.continuesWith("<script", i):
      let e = low.find("</script>", i)
      if e < 0: break
      i = e + 9
      continue
    if not inTag and low.continuesWith("<style", i):
      let e = low.find("</style>", i)
      if e < 0: break
      i = e + 8
      continue
    let ch = s[i]
    if ch == '<': inTag = true
    elif ch == '>':
      inTag = false
      body.add ' '
    elif not inTag:
      body.add ch
    inc i
  collapse(body)

proc fetchPage(url: string): string =
  ## Fallback extractor for results RustXNG returned without page text.
  try:
    var c = newHttpClient(timeout = 20_000, userAgent = UA)
    defer: c.close()
    c.headers = newHttpHeaders({"Accept": "text/html,application/xhtml+xml", "Accept-Encoding": "identity"})
    let body = c.getContent(url)
    result = stripHtml(body)
  except CatchableError:
    result = ""

proc rxngSearch(searchUrl, q: string, n: int, withContent: bool): JsonNode =
  var c = newHttpClient(timeout = 90_000)
  defer: c.close()
  var url = searchUrl & "/search?q=" & encodeUrl(q) & "&format=json&max_results=" & $n
  if withContent: url.add "&include_raw_content=1"
  dbg("GET " & url)
  result = parseJson(c.getContent(url))

proc chat(key, model, sys, user: string, maxTokens = 2000, temp = 0.2): string =
  var c = newHttpClient(timeout = 180_000)
  defer: c.close()
  c.headers = newHttpHeaders({
    "Content-Type": "application/json",
    "Authorization": "Bearer " & key,
    "HTTP-Referer": envOr("SCRY_REFERER", "https://github.com/MrSpaghatti/scry"),
    "X-Title": "scry",
    "Accept-Encoding": "identity"
  })
  let payload = %*{
    "model": model,
    "messages": [
      {"role": "system", "content": sys},
      {"role": "user", "content": user}
    ],
    "max_tokens": maxTokens,
    "temperature": temp
  }
  let resp = c.postContent(OrUrl, $payload)
  let j = parseJson(resp)
  if j.hasKey("error"):
    quit("scry: upstream error: " & $j["error"], 3)
  if not j.hasKey("choices") or j["choices"].len == 0:
    quit("scry: no choices in response: " & resp[0 ..< min(400, resp.len)], 3)
  let msg = j["choices"][0]["message"]
  if msg.hasKey("content") and msg["content"].kind == JString:
    result = msg["content"].getStr()
  if result.len == 0 and msg.hasKey("reasoning") and msg["reasoning"].kind == JString:
    # reasoning models can spend the whole budget thinking and leave content null
    result = msg["reasoning"].getStr()
  if result.len == 0:
    quit("scry: empty content from " & model & " (finish_reason=" &
      (if j["choices"][0].hasKey("finish_reason"): $j["choices"][0]["finish_reason"] else: "?") & ")", 3)

type
  Candidate = object
    idx: int
    title: string
    url: string
    snippet: string
    page: string

proc main() =
  var args: seq[string] = @[]
  var topN = 12
  var showSources = true
  for p in commandLineParams():
    if p == "--debug": debugMode = true
    elif p == "--no-sources": showSources = false
    elif p == "--n":
      discard
    else:
      args.add p
  # --n <k>
  let raw = commandLineParams()
  for i, p in raw:
    if p == "--n" and i + 1 < raw.len:
      topN = parseInt(raw[i + 1])
      args = args.filterIt(it != raw[i + 1])

  let question = args.join(" ").strip()
  if question.len == 0:
    quit("usage: scry [--n N] [--debug] \"question\"", 2)

  let searchUrl = envOr("RUSTXNG_URL", DefSearchUrl)
  let rerankModel = envOr("SCRY_RERANK_MODEL", DefRerank)
  let synthModel = envOr("SCRY_SYNTH_MODEL", DefSynth)
  let key = apiKey()

  # ---- 1. search -----------------------------------------------------------
  var t0 = epochTime()
  let res = rxngSearch(searchUrl, question, topN, true)
  dbg("search: " & formatFloat(epochTime() - t0, ffDecimal, 2) & "s")

  var cands: seq[Candidate] = @[]
  if res.hasKey("results"):
    for i in 0 ..< res["results"].len:
      let r = res["results"][i]
      var page = ""
      if r.hasKey("raw_content") and r["raw_content"].kind == JString:
        page = r["raw_content"].getStr()
      cands.add Candidate(
        idx: i,
        title: (if r.hasKey("title"): r["title"].getStr() else: ""),
        url: (if r.hasKey("url"): r["url"].getStr() else: ""),
        snippet: (if r.hasKey("content"): r["content"].getStr() else: ""),
        page: page
      )
  if cands.len == 0:
    quit("scry: no search results", 4)
  dbg("candidates: " & $cands.len & ", with page text: " & $cands.countIt(it.page.len > 200))

  # ---- 2. rerank -----------------------------------------------------------
  t0 = epochTime()
  var listing = ""
  for c in cands:
    listing.add "[" & $c.idx & "] " & c.title & "\n    " & c.url & "\n    " &
      c.snippet[0 ..< min(280, c.snippet.len)] & "\n"
  let rerankSys = "You rank search results for relevance to a question. " &
    "Reply with ONLY a JSON array of result numbers, most relevant first. " &
    "Include at most 6. Exclude results that cannot help answer the question " &
    "(unrelated pages, job listings, product pages for the wrong thing). No prose."
  var order: seq[int] = @[]
  try:
    let rr = chat(key, rerankModel, rerankSys, "Question: " & question & "\n\nResults:\n" & listing, 200, 0.0)
    dbg("rerank raw: " & rr)
    let a = rr.find('[')
    let b = rr.rfind(']')
    if a >= 0 and b > a:
      for v in parseJson(rr[a .. b]):
        order.add v.getInt()
  except CatchableError as e:
    dbg("rerank failed: " & e.msg)
  dbg("rerank: " & formatFloat(epochTime() - t0, ffDecimal, 2) & "s -> " & $order)

  var picked: seq[Candidate] = @[]
  for i in order:
    for c in cands:
      if c.idx == i and picked.len < MaxSources:
        picked.add c
  if picked.len == 0:
    for c in cands:
      if picked.len < MaxSources: picked.add c

  # ---- 3. fill in page text ------------------------------------------------
  t0 = epochTime()
  var fetched = 0
  for c in mitems(picked):
    if c.page.len < 200:
      c.page = fetchPage(c.url)
      if c.page.len > 200: inc fetched
    if c.page.len == 0:
      c.page = c.snippet
  dbg("fallback fetch: " & $fetched & " pages in " & formatFloat(epochTime() - t0, ffDecimal, 2) & "s")

  # ---- 4. synthesize -------------------------------------------------------
  t0 = epochTime()
  var ctx = ""
  for n, c in picked:
    ctx.add "\n--- SOURCE " & $(n + 1) & ": " & c.title & " (" & c.url & ")\n"
    ctx.add c.page[0 ..< min(MaxPageChars, c.page.len)] & "\n"

  let synthSys = """You answer questions using ONLY the numbered sources provided.
Rules:
- Cite every factual claim with the matching source number in square brackets, e.g. [2].
- If the sources disagree, say so and attribute each side.
- If the sources do not answer the question, say that plainly instead of guessing.
- Be direct and dense. No preamble, no "based on the sources". Lead with the answer.
- Use short paragraphs or tight bullets. Code and commands go in fenced blocks."""
  let synthUser = "Question: " & question & "\n\nSources:\n" & ctx
  let answer = chat(key, synthModel, synthSys, synthUser, 1800, 0.3)
  dbg("synth: " & formatFloat(epochTime() - t0, ffDecimal, 2) & "s")

  echo answer.strip()
  if showSources:
    echo ""
    echo "Sources"
    for n, c in picked:
      echo "  [" & $(n + 1) & "] " & c.title & " — " & c.url

when isMainModule:
  main()
