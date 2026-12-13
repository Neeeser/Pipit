# Notice

`tokenizer.json` is the tokenizer of Parakeet CTC 0.6B by NVIDIA
(https://huggingface.co/nvidia/parakeet-ctc-0.6b, revision
ad09ba1cc62743fbc9814de5d2016fca9096485a), licensed under the Creative Commons
Attribution 4.0 International License
(https://creativecommons.org/licenses/by/4.0/).

Pipit changed the file: its merges are rewritten from pairs to `"a b"` strings.
The vocabulary and token identifiers are unchanged.
`scripts/make-aligner-tokenizer.py` makes the changed file from the original.
