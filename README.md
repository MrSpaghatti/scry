# scry

**A local, Perplexity-style answer engine in Nim.** Ask a question, get a dense
cited answer — search, rerank, synthesize. No GPU, no local model, no venv:
one static binary and an OpenRouter key.

```
$ scry "why does my tailscale node show offline"
```

## How it works

```
question ──► search ──► rerank ──► fill gaps ──► synthesize ──► cited answer
              │            │           │              │
           SearXNG      cheap LLM   direct fetch   strong LLM
        (+ page text)   drops junk   for missing    w/ [n] citations
                                       pages
```

1. **Search** — a SearXNG-compatible endpoint (RustXNG by default) is queried with
   `include_raw_content=1`, so the server fetches and extracts page text itself.
2. **Rerank** — a cheap instruct model orders the candidates and *drops* ones that
   cannot help (job listings, wrong product pages, stale copies).
3. **Fill gaps** — results that came back without page text get fetched and
   tag-stripped locally.
4. **Synthesize** — a stronger model writes the answer using *only* the numbered
   sources, citing each factual claim as `[n]`.

The rerank stage is the point. Raw search ranking is bad — it surfaces job posts
and dead product pages — and stripping those out is what makes the output usable.

## Requirements

- Nim ≥ 2.0 (with `--ssl` support, i.e. `openssl` present)
- A SearXNG-compatible search endpoint returning JSON (`format=json`)
- An OpenRouter API key

## Build

```sh
nim c -d:release -d:ssl --hints:off -o:scry scry.nim
```

`-d:ssl` is required — OpenRouter is HTTPS.

## Configuration

All via environment variables (or a `./.env`):

| Variable | Default | Purpose |
|---|---|---|
| `RUSTXNG_URL` | `http://localhost:8899` | SearXNG-compatible JSON endpoint |
| `OPENROUTER_API_KEY` | *(falls back to `./.env`, then `~/.config/scry/.env`)* | API key |
| `SCRY_RERANK_MODEL` | `meta-llama/llama-3.1-8b-instruct` | Cheap model for the rerank stage |
| `SCRY_SYNTH_MODEL` | `google/gemini-3-flash-preview` | Strong model for the answer |
| `SCRY_DEBUG=1` | *(off)* | Print per-stage timings to stderr |

## Usage

```sh
scry "how do I install ROCm on gfx1201"
scry --n 20 --debug "why does my tailscale node show offline"
scry --no-sources "question"        # answer only, no source list
```

## Design notes

These are the lessons that shaped the code — worth reading if you build something similar.

- **The rerank model must not be a reasoning model.** `openai/gpt-oss-20b` spends
  its whole token budget thinking and returns `content: null`. `chat()` now falls
  back to the `reasoning` field and hard-fails instead of silently returning `""`.
- **Don't trust the search layer's ranking.** RustXNG put a `jobs.lever.co` posting
  in the top 5 for "kernel scheduler cfs". That is exactly what the rerank stage
  exists to remove — do not delete it.
- **Empty page text is ambiguous.** Older RustXNG has no `raw_content_status`, so a
  zero-length page is indistinguishable from a robots-blocked one. The fallback
  fetcher covers the gap.
- **HTML stripping is hand-rolled**, not a dependency — enough to drop `<script>`
  and `<style>` and collapse whitespace, which is all this needs.

## License

MIT — see [LICENSE](LICENSE).
