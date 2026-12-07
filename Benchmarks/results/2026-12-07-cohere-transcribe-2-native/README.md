# Cohere Transcribe 2 in Pipit's own engine

Run on an Apple M5 Max with 48 GB on 2026-12-07, at the commit and with the
uncommitted changes in `provenance.json`. The models are FluidVoice's 8-bit
Core ML builds, `FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit` at
`50e66994fb31ee6d32d3945ccde0690ecbdcb14f` and
`FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit` at
`59bc2dd5f886afe08c6554777625effbc7124f9e`, run by `CohereTranscribe2Engine`
as the app runs them (engines `cohere-2-nano` and `cohere-2`).

## Question

Does the Swift Core ML engine reproduce what the MLX runs of
[the quantized record](../2026-12-07-cohere-transcribe-2-quantized/README.md)
measured, and how fast is it?

In short: yes. Word error alone is within half a point of the 8-bit MLX runs on
every track type, word timings are the same, and through the pipeline both
models score lower tcpWER than Parakeet on every one of the 30 simulated calls,
as the MLX runs did.

## Engines alone

The 11 engine tracks, all in one `pipit-eval asr` process, model load included.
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
author, the same run took 122.9 s (51x); a Python prototype of the same Core ML
pipeline over the 11 tracks gave the same word error with the decoder on either chip
(within 0.2 points by track type) and ran 1.7 times faster with it on the
Neural Engine (4.0 ms a token against 7.7 ms on one 35 s clip), which is why
the engine puts it there.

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

The Parakeet column is the first record's. Repeated 8-grams over the 14
`deciding` cases: 5 for Nano and 10 for the 2B model, against 7 for Parakeet;
the loop guard kept Nano's loop on `EN2002d` away. Per 6-minute `deciding`
case the whole pipeline took 4.3 s to 5.1 s with Nano and 3.5 s to 4.9 s with
Parakeet.

## Limits

- One run per configuration through the pipeline.
- The `deciding` and `calls` runs used a build whose install receipts named
  the models `cohere-transcribe-2-…-coreml-8bit-<revision>`, before that name
  was shortened to fit the diagnostics token. The model files, the engine and
  the backend identifiers in the rows are the same.
- The 2B model's Hugging Face revision is not in `provenance.json`, because
  that cache was filled by revision rather than by branch; it is the pinned
  revision above, which `LocalSpeechStack.cohere2Revision` names.
