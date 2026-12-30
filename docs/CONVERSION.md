# Miai 2613 for Core ML · Conversion notice

**Miai Mahjong by nanomena**
https://riichi.miai.moe/

These are modified derivatives of the [Miai 2613 checkpoints](https://github.com/nanomena/mikiri/releases/tag/v2613).
Copyright (c) 2026 nanomena. All weights remain under Miai Model License 1.0.
A copy of the license and a modification notice are included both with this release and inside each archive.
No endorsement by the original author is implied. No training or distillation was used.

## What changed

- Converted each of the three published networks independently from its BF16/F32 tensors into a Core ML ML Program targeting macOS 14 and iOS 17. Expanded BF16 to FP32 exactly before building the graph. The source checkpoints and Mikiri revision are pinned in [release.json](https://github.com/Sunalamye/MiaiCoreML/blob/v0.1.1/scripts/release.json).
- Replaced native matrix operations with Core ML operators. Kept the six temporal layers, grouped-query attention, rotary positions, policy, value, ending, temperature and tile-danger heads. Inputs and outputs use FP32 except for integer observation IDs.
- Made the history explicit. The host owns 127 previous slots, passes them with the observation and commits a BF16-grid K/V update only after successful prediction. The current observation is the 128th slot at full capacity. Each seat and hand has independent history.
- Each variant ships as one FP32 program. Both CPU and GPU configurations use that same artifact. The automatic setting allows Core ML to pick compatible execution devices.
- The Apple Archive files use LZFSE. Each contains a source ML package, license and notice. Install one variant at a time. The app verifies the selected file against a verified, signed remote catalog and compiles it for the device.
- For the measured errors, device traces, limitations and reproducible procedure see the [M1 Max report](https://github.com/Sunalamye/MiaiCoreML/blob/v0.1.1/reports/benchmarks.md). Results are specific to the fixtures and hardware tested.

## Choosing a file

| Table | Profile | File prefix |
| --- | --- | --- |
| Three players | A, B or C | Miai-3p-2613- |
| Four players | A, B or C | Miai-4p-2613- |
| Four players | H | Miai-4p-H-2613- |

The next component is fp32. The suffix is the first 12 hexadecimal characters of the archive's SHA-256. Use the complete digest in catalog.json or SHA256SUMS for verification. The models-2613 release includes a signed snapshot of the catalog (catalog.json and v1.sig). The SDK v0.1.1 contains a trust key and a fixed catalog endpoint. Neither the catalog nor weights are bundled. Opening settings refreshes metadata only. No model is downloaded by opening settings or starting a review.

The same inference interface supports incremental analysis and post-game review. The author asks users to avoid real-time assistance in online matches against other people. This fair-play recommendation appears in the release notes. Observe the rules of the service you use.
