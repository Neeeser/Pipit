# Cohere Transcribe 2 in Pipit's own engine

Run on an Apple M5 Max with 48 GB on 2026-12-07, at the commit and with the
uncommitted changes in `provenance.json`. The models are FluidVoice's 8-bit
Core ML builds, `FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit` at
`50e66994fb31ee6d32d3945ccde0690ecbdcb14f` and
`FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit` at
`59bc2dd5f886afe08c6554777625effbc7124f9e`, run by `CohereTranscribe2Engine`
as the app runs them (engines `cohere-2-nano` and `cohere-2` in the pipeline
rows, `native-cohere-2-nano` and `native-cohere-2` in the engine files). The app
now downloads byte-for-byte copies of these builds, model card aside, from
`neeeeser/cohere-transcribe-2.0-nano-coreml-8bit` and
`neeeeser/cohere-transcribe-2.0-coreml-8bit`.

## Question

Does the Swift Core ML engine reproduce what the MLX runs of
[the quantized record](../2026-12-07-cohere-transcribe-2-quantized/README.md)
measured, and how fast is it?

In short: yes. Word error alone is within half a point of the 8-bit MLX runs on
every track type, word timings are the same, and through the pipeline both
models score lower tcpWER than Parakeet on every one of the 30 simulated calls,
as the MLX runs did.

## Engines alone

The 11 engine tracks, all in one `pipit-eval asr` process, model load included
(`speed-runs.json`; the per-track `processingSeconds` in the engine files are
that total spread over the tracks by length).
Speed is for the build in this record: Nano's decoder on the Neural Engine as
its build names, the 2B model's encoder on the GPU and its decoder on the
Neural Engine.

| Engine | AMI call audio | AMI local mic | Synthetic call audio | Synthetic local mic | Synthetic in person | Speed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Cohere Transcribe 2 Nano, Core ML | 25.1% | 10.2% | 7.8% | 2.6% | 8.9% | 159x |
| Cohere Transcribe 2, Core ML | 24.8% | 10.7% | 6.9% | 2.1% | 8.7% | 107x |
| Nano, 8-bit MLX | 25.0% | 10.2% | 7.8% | 2.6% | 9.0% | 242x |
| 2B, 8-bit MLX | 24.6% | 11.0% | 6.6% | 2.1% | 8.7% | 140x |
| Parakeet TDT v3 | 28.8% | 14.2% | 8.8% | 2.8% | 10.3% | 207x |

The MLX speeds are one window at a time, as the Core ML engine decodes. Median
word start gap: 0.110 s for Nano and 0.115 s for the 2B model, the same as
MLX. With the 2B model's decoder on the GPU, as its build was measured by its
author, the same run took 122.9 s (51x; transcripts not kept). A Python
prototype of the same Core ML pipeline over the 11 tracks
(`coreml-proto-2b-*` in `engine-scores.json` and `prototype-transcripts.json.gz`)
gave the same word error with the decoder on either chip, within 0.2 points by
track type, in 100.0 s on the Neural Engine against 170.1 s on the GPU; on one
35 s clip that was 4.0 ms a token against 7.7 ms. That is why the engine puts
the decoder on the Neural Engine.

## Whole pipeline

`pipit-eval bench --diarizer local`, one run each. tcpWER, lower is better.

| Suite | Parakeet | Nano, Core ML | 2B, Core ML |
| --- | ---: | ---: | ---: |
| `deciding`, 14 cases, mean | 47.7% | 46.0% | 45.4% |
| `deciding`, cases better than Parakeet | | 13 of 14 | 14 of 14 |
| `calls`, 30 cases, mean | 28.1% | 25.6% | 24.9% |
| `calls`, cases better than Parakeet | | 30 of 30 | 30 of 30 |
| `calls`, attribution | 87.8% | 96.5% | 97.2% |
| `calls`, DER | 29.0% | 23.9% | 22.9% |

The Parakeet column comes from the first record for `deciding` and from the
quantized record for `calls`. Repeated 8-grams over the 14
`deciding` cases: 5 for Nano and 10 for the 2B model, against 7 for Parakeet;
the loop guard kept Nano's loop on `EN2002d` away. Over the 12 `deciding`
cases of about 6 minutes, the whole pipeline took 3.4 s to 6.6 s a case with
Nano, 4.8 s to 11.0 s with the 2B model and 2.6 s to 6.3 s with Parakeet.

## Limits

- One run per configuration through the pipeline.
- The `deciding` and `calls` runs used a build whose install receipts named
  the models `cohere-transcribe-2-…-coreml-8bit-<revision>`, before that name
  was shortened to fit the diagnostics token. The model files, the engine and
  the backend identifiers in the rows are the same.
- The 2B build's Hugging Face revision is not in `provenance.json`, because
  that cache was filled by revision rather than by branch; it is the FluidVoice
  revision above. `LocalSpeechStack.cohere2Revision` names the revision of the
  project's copy, `a835adff`, whose files other than the model card have the
  same digests.
- `provenance.json` records the engine tracks under `inputs` and, added after
  the runs, the `deciding` recordings and the call tracks under
  `pipelineInputs`.
