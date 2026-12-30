# Acknowledgements

Voice Scribe is MIT licensed (see [LICENSE](LICENSE)). It builds on the work below, which keeps its own licences.

## Speech models

The models aren't included in this repository. FluidAudio downloads them from Hugging Face when they're first needed. Those marked CC-BY-4.0 are under the [Creative Commons Attribution 4.0 licence](https://creativecommons.org/licenses/by/4.0/).

All of these are modified versions of the original models, converted to Core ML by [Fluid Inference](https://huggingface.co/FluidInference). Voice Scribe makes no further changes to them.

| Model | Used for | Credit | Licence |
|---|---|---|---|
| [Bark 3.0 and Bark 3.0 Clean](https://huggingface.co/FluidInference/bark-3.0-coreml) | Transcription | [Underdog Bark 3.0](https://huggingface.co/ConwayResearch/Underdog-Bark-3.0) and [Bark 3.0 Clean](https://huggingface.co/ConwayResearch/Underdog-Bark-3.0-Clean) by Conway Research, post-trained and compressed from [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) (© NVIDIA Corporation) and [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) (© Moondream) | CC-BY-4.0 |
| [Parakeet Ultra](https://huggingface.co/FluidInference/parakeet-ultra-coreml) | Transcription | [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) by Moondream, post-trained from NVIDIA's [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) | CC-BY-4.0 |
| [Parakeet v2](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml) | Transcription | [Parakeet TDT 0.6B v2](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) by NVIDIA | CC-BY-4.0 |
| [Speaker diarisation](https://huggingface.co/FluidInference/speaker-diarization-coreml) | Telling speakers apart on calls | [Community-1](https://huggingface.co/pyannote/speaker-diarization-community-1) by pyannote, with speaker embeddings from WeSpeaker and PLDA parameters from BUT Speech@FIT (Brno University of Technology). See the [full notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md) | CC-BY-4.0 |
| [Silero VAD](https://huggingface.co/FluidInference/silero-vad-coreml) | Finding speech in call recordings | [Silero VAD](https://github.com/snakers4/silero-vad), © 2020-present Silero Team | MIT |

### Papers behind the speaker diarisation models

- Alexis Plaquet and Hervé Bredin, "Powerset multi-class cross entropy loss for neural speaker diarization", Proc. INTERSPEECH 2023.
- Hongji Wang, Chengdong Liang, Shuai Wang, Zhengyang Chen, Binbin Zhang, Xu Xiang, Yanlei Deng and Yanmin Qian, "Wespeaker: A research and production oriented speaker embedding learning toolkit", ICASSP 2023.
- Federico Landini, Ján Profant, Mireia Diez and Lukáš Burget, "Bayesian HMM clustering of x-vector sequences (VBx) in speaker diarization: theory, implementation and analysis on standard tasks", Computer Speech & Language, 2022.

## Swift packages

| Package | Used for | Licence |
|---|---|---|
| [FluidAudio](https://github.com/FluidInference/FluidAudio) by Fluid Inference | Running the speech models on the Neural Engine | Apache 2.0. It includes third-party code under [its own licences](https://github.com/FluidInference/FluidAudio/tree/main/ThirdPartyLicenses) |
| [HotKey](https://github.com/soffes/HotKey), © 2017–2019 Sam Soffes | Global keyboard shortcuts | MIT |
