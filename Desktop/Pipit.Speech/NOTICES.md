# Speech and echo components

Pipit processes recordings on this computer. Downloading the speech models
contacts GitHub and Hugging Face. The downloader sends no recordings, transcripts
or saved voice profiles. Users create voice profiles separately on their computer.
Keep them out of installers, model bundles and support reports.

## Included in the app

| Component | Purpose and source | Terms |
| --- | --- | --- |
| LocalVQE v1.4-AEC 2.7K | Pipit ports the [adaptive filter](https://github.com/localai-org/LocalVQE/blob/f53063c9eb2a85f96479867d1dd911dc3bf6319b/localvqe/daf_frontend.cpp) to C# and aligns the recordings before filtering. It uses the [published F32 weights](https://huggingface.co/LocalAI-io/LocalVQE) unchanged. | [Apache 2.0](https://github.com/localai-org/LocalVQE/blob/f53063c9eb2a85f96479867d1dd911dc3bf6319b/LICENSE) |
| DTLN-aec-512 | Nils L. Westhausen’s [pretrained model](https://github.com/breizhn/DTLN-aec/tree/9d24e128b4f409db18227b8babb343016625921f/pretrained_models) removes residual echo. Pipit repacks [Fastrepl’s ONNX exports](https://github.com/fastrepl/anarlog/tree/172c9847c3d92caf836cad37357f4aaff60b1c09/crates/aec/data/models) into one file. All 26 tensors match the author’s original 512-unit models after accounting for matrix layout. | [DTLN-aec MIT](https://github.com/breizhn/DTLN-aec/blob/9d24e128b4f409db18227b8babb343016625921f/LICENSE) and [Fastrepl MIT](https://github.com/fastrepl/anarlog/blob/172c9847c3d92caf836cad37357f4aaff60b1c09/LICENSE) |
| [sherpa-onnx 2.0.4](https://www.nuget.org/packages/org.k2fsa.sherpa.onnx/2.0.4) | Creates and compares voice features using WeSpeaker. The app includes the .NET bindings and the native library for its operating system and processor. | [Apache 2.0](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/LICENSE) |
| [ONNX Runtime 1.28.2](https://github.com/microsoft/onnxruntime/tree/v1.28.2) | Runs the WeSpeaker model through sherpa-onnx. | [MIT](https://github.com/microsoft/onnxruntime/blob/v1.28.2/LICENSE) and [third-party notices](ONNXRuntime-ThirdPartyNotices.txt) |

For the echo filter, see Westhausen and Meyer, [Acoustic Echo Cancellation with
the Dual-Signal Transformation LSTM Network](https://doi.org/10.1109/ICASSP39728.2021.9413510).
The model authors credit Microsoft’s [DNS Challenge](https://github.com/microsoft/DNS-Challenge)
and [AEC Challenge](https://github.com/microsoft/AEC-Challenge) datasets.
[LocalVQE’s safety notice](https://huggingface.co/LocalAI-io/LocalVQE#safety)
warns that the filter can suppress distressed speech. Do not rely on filtered
audio in an emergency. Pipit keeps the original microphone track.

## Downloaded when the user installs offline transcription

Pipit verifies the byte count and SHA-256 digest of each download. It uses the
following published builds without changing their weights.

| Component | Purpose and source | Terms |
| --- | --- | --- |
| [transcribe.cpp 0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) | Runs transcription, speech detection and speaker separation. Its native package includes ggml, miniz and Silero VAD notices under `licenses/`. | [MIT](https://github.com/handy-computer/transcribe.cpp/blob/v0.6.0/LICENSE) and the included component notices |
| [Cohere Transcribe 2 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) | Transcribes speech. Handy-computer [converted the model to Q8_0 GGUF](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/tree/e964315c3683c5c767418452ccce0819f455ac11). | [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) |
| [Silero VAD 6.2](https://github.com/snakers4/silero-vad) | Finds speech. Handy-computer [converted the model to F32 GGUF](https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/tree/a9b2d61c20ae4ddf3644edb34969e8185a485448). | [MIT](https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/blob/main/LICENSE) |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) | Determines who spoke when. Handy-computer [converted the model to Q8_0 GGUF](https://huggingface.co/handy-computer/Nemotron-3-Diarization-gguf/tree/dfb4385f5adcd8a108821404b787dbf3835b4590). | [OpenMDW 1.1](https://openmdw.ai/license/1-1/) |
| [WeSpeaker ResNet34-LM, VoxCeleb](https://github.com/wenet-e2e/wespeaker/blob/master/docs/pretrained.md#model-license) | Recognizes saved voices. The sherpa-onnx team [added metadata and renamed the ONNX file](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/scripts/wespeaker/run.sh) for its [speaker recognition release](https://github.com/k2-fsa/sherpa-onnx/releases/tag/speaker-recongition-models). | [Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/legalcode) |

## Redistributing Pipit or mirroring the downloads

Keep [ModelNotices.txt](ModelNotices.txt) and
[ONNXRuntime-ThirdPartyNotices.txt](ONNXRuntime-ThirdPartyNotices.txt)
with this notice. The former contains the model agreements, attributions and
native dependency notices. The latter is Microsoft’s
[notice file for this ONNX Runtime release](https://github.com/microsoft/onnxruntime/blob/v1.28.2/ThirdPartyNotices.txt).

- Preserve copyright, permission notices, conditions and disclaimers for MIT
  and BSD components. Keep the Apache 2.0 license, applicable attribution
  notices and notices of modifications with the Apache components.
- Retain the OpenMDW 1.1 agreement and applicable origin notices when
  redistributing Nemotron. It places no restrictions on model outputs.
- Credit the WeSpeaker team, link to CC BY 4.0 and identify changes. Preserve
  previous modification notices. Do not suggest endorsement or add restrictions
  that prevent someone from exercising the licensed rights.
- Retain the native package’s license tree when mirroring or redistributing it.
  A model license does not grant consent to record or identify a person.

The [sherpa-onnx build](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/CMakeLists.txt)
also references [Kaldi native fbank](https://github.com/csukuangfj/kaldi-native-fbank/tree/v1.23.3),
[Kaldi native I/O](https://github.com/csukuangfj/kaldi_native_io/tree/v1.23.2),
[Kaldi decoder](https://github.com/k2-fsa/kaldi-decoder/tree/v0.6.5),
[Kaldi HMM GMM](https://github.com/csukuangfj/kaldi-hmm-gmm/tree/v1.4.0),
[kaldifst](https://github.com/k2-fsa/kaldifst/tree/v1.9.2),
[OpenFst](https://github.com/csukuangfj/openfst/tree/v1.8.5-2026-11-21),
[simple-sentencepiece](https://github.com/pkufool/simple-sentencepiece/tree/v0.7),
[KISS FFT](https://github.com/mborgerding/kissfft/tree/febd4caeed32e33ad8b2e0bb5ea77542c40f18ec),
[utf8proc](https://github.com/JuliaStrings/utf8proc/tree/v2.12.0),
[hclust-cpp](https://github.com/csukuangfj/hclust-cpp/tree/2026-02-25)
and [JSON for Modern C++](https://github.com/nlohmann/json/tree/v3.12.0).
The exact set linked depends on the target build.
