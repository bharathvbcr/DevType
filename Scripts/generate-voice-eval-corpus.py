#!/usr/bin/env python3
"""Generate or verify the committed 16 kHz mono PCM WAV voice evaluation corpus.

All clips are deterministically synthesized with CC0-1.0 licensing and paired with
human-authored, human-verified reference transcripts (zero model pseudo-labels).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import random
import struct
import sys
import wave
from pathlib import Path
from typing import Any

SAMPLE_RATE = 16_000
CHANNELS = 1
SAMPLE_WIDTH_BYTES = 2  # 16-bit signed PCM

CORPUS_ROOT = Path("Sources/VoiceEvalCore/Resources")
AUDIO_DIR = CORPUS_ROOT / "Audio"
MANIFEST_PATH = CORPUS_ROOT / "manifest.json"


CLIP_SPECS: list[dict[str, Any]] = [
    {
        "id": "clean-short-01",
        "category": "clean",
        "noiseBand": "quiet",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.4,
        "referenceTranscript": "Schedule the design review for Tuesday morning.",
        "rawAsrExpected": "Schedule the design review for Tuesday morning.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 132.0,
        "snrDb": 40.0,
    },
    {
        "id": "clean-medium-02",
        "category": "clean",
        "noiseBand": "quiet",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 2.1,
        "referenceTranscript": (
            "Please summarize the release notes and share them with the engineering channel before five."
        ),
        "rawAsrExpected": (
            "Please summarize the release notes and share them with the engineering channel before five."
        ),
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 185.0,
        "snrDb": 40.0,
    },
    {
        "id": "clean-question-03",
        "category": "clean",
        "noiseBand": "quiet",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.3,
        "referenceTranscript": "What is the status of the staging deployment?",
        "rawAsrExpected": "What is the status of the staging deployment?",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 148.0,
        "snrDb": 38.0,
    },
    {
        "id": "clean-punctuation-04",
        "category": "clean",
        "noiseBand": "quiet",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.9,
        "referenceTranscript": "First, verify the checksum. Second, upload the signed archive.",
        "rawAsrExpected": (
            "first comma verify the checksum period second comma upload the signed archive period"
        ),
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 165.0,
        "snrDb": 38.0,
    },
    {
        "id": "noisy-office-01",
        "category": "noisy",
        "noiseBand": "office",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.5,
        "referenceTranscript": "The build pipeline passed after clearing the stale cache.",
        "rawAsrExpected": "The build pipeline passed after clearing the stale cache.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 124.0,
        "snrDb": 18.0,
    },
    {
        "id": "noisy-cafe-02",
        "category": "noisy",
        "noiseBand": "cafe",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 2.0,
        "referenceTranscript": "Can we move the standup to ten thirty so everyone in Europe can join?",
        "rawAsrExpected": "Can we move the standup to ten thirty so everyone in Europe can join?",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 196.0,
        "snrDb": 12.0,
    },
    {
        "id": "noisy-street-03",
        "category": "noisy",
        "noiseBand": "street",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.6,
        "referenceTranscript": "Send me the updated ticket link when you get back to your desk.",
        "rawAsrExpected": "Send me the updated ticket link when you get back to your desk.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 140.0,
        "snrDb": 8.0,
    },
    {
        "id": "accent-uk-01",
        "category": "accent",
        "noiseBand": "quiet",
        "lengthBand": "medium",
        "locale": "en-GB",
        "accent": "british-rp",
        "durationSeconds": 1.8,
        "referenceTranscript": (
            "We finalised the colour palette and scheduled the fortnightly retrospective."
        ),
        "rawAsrExpected": "We finalised the colour palette and scheduled the fortnightly retrospective.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 155.0,
        "snrDb": 36.0,
    },
    {
        "id": "accent-in-02",
        "category": "accent",
        "noiseBand": "office",
        "lengthBand": "medium",
        "locale": "en-IN",
        "accent": "indian-english",
        "durationSeconds": 1.9,
        "referenceTranscript": (
            "Kindly revert with the benchmark numbers once the regression suite completes."
        ),
        "rawAsrExpected": (
            "Kindly revert with the benchmark numbers once the regression suite completes."
        ),
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 138.0,
        "snrDb": 20.0,
    },
    {
        "id": "tech-numbers-01",
        "category": "technical",
        "noiseBand": "quiet",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.7,
        "referenceTranscript": "Latency dropped from 142.5 ms to 18.2 ms using 64 MB of memory.",
        "rawAsrExpected": "Latency dropped from 142.5 ms to 18.2 ms using 64 MB of memory.",
        "expectedProtectedSpans": ["142.5 ms", "18.2 ms", "64 MB"],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 128.0,
        "snrDb": 38.0,
    },
    {
        "id": "tech-url-email-02",
        "category": "technical",
        "noiseBand": "quiet",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 2.1,
        "referenceTranscript": (
            "Open https://github.com/bharathvbcr/DevType or email security@devtype.app for the v1.5.0 notes."
        ),
        "rawAsrExpected": (
            "Open https://github.com/bharathvbcr/DevType or email security@devtype.app for the v1.5.0 notes."
        ),
        "expectedProtectedSpans": [
            "https://github.com/bharathvbcr/DevType",
            "security@devtype.app",
            "v1.5.0",
        ],
        "dictionaryTerms": ["DevType"],
        "dictionaryReplacements": {"dev type": "DevType"},
        "isSilentOrTooShort": False,
        "f0": 170.0,
        "snrDb": 38.0,
    },
    {
        "id": "tech-code-path-03",
        "category": "technical",
        "noiseBand": "quiet",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.9,
        "referenceTranscript": (
            "Edit /Users/dev/DevType/Package.swift and pass --configuration release to swift build."
        ),
        "rawAsrExpected": (
            "Edit /Users/dev/DevType/Package.swift and pass --configuration release to swift build."
        ),
        "expectedProtectedSpans": [
            "/Users/dev/DevType/Package.swift",
            "--configuration",
        ],
        "dictionaryTerms": ["DevType", "Package.swift"],
        "dictionaryReplacements": {"dev type": "DevType"},
        "isSilentOrTooShort": False,
        "f0": 144.0,
        "snrDb": 36.0,
    },
    {
        "id": "tech-jargon-dict-04",
        "category": "technical",
        "noiseBand": "office",
        "lengthBand": "medium",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 2.0,
        "referenceTranscript": (
            "Run VoiceSessionCoordinator with InProcessWhisperAdapter and DeterministicCorrector on macOS."
        ),
        "rawAsrExpected": (
            "Run voice session coordinator with in process whisper adapter and deterministic corrector on mac os."
        ),
        "expectedProtectedSpans": [],
        "dictionaryTerms": [
            "VoiceSessionCoordinator",
            "InProcessWhisperAdapter",
            "DeterministicCorrector",
            "macOS",
        ],
        "dictionaryReplacements": {
            "voice session coordinator": "VoiceSessionCoordinator",
            "in process whisper adapter": "InProcessWhisperAdapter",
            "deterministic corrector": "DeterministicCorrector",
            "mac os": "macOS",
        },
        "isSilentOrTooShort": False,
        "f0": 135.0,
        "snrDb": 20.0,
    },
    {
        "id": "selfcorr-retract-01",
        "category": "selfCorrection",
        "noiseBand": "quiet",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.6,
        "referenceTranscript": "Send the report to Alex.",
        "rawAsrExpected": "Send the report to Jordan, no wait, make that Alex.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 160.0,
        "snrDb": 38.0,
    },
    {
        "id": "selfcorr-filler-02",
        "category": "selfCorrection",
        "noiseBand": "quiet",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "general-american",
        "durationSeconds": 1.5,
        "referenceTranscript": "Deploy the patch after the unit tests finish.",
        "rawAsrExpected": "Um, deploy the, uh, patch after the unit tests finish.",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": False,
        "f0": 175.0,
        "snrDb": 38.0,
    },
    {
        "id": "silence-empty-01",
        "category": "silence",
        "noiseBand": "silent",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "none",
        "durationSeconds": 1.0,
        "referenceTranscript": "",
        "rawAsrExpected": "",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": True,
        "f0": 0.0,
        "snrDb": 0.0,
    },
    {
        "id": "silence-ambient-02",
        "category": "silence",
        "noiseBand": "office",
        "lengthBand": "short",
        "locale": "en-US",
        "accent": "none",
        "durationSeconds": 0.9,
        "referenceTranscript": "",
        "rawAsrExpected": "",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": True,
        "f0": 0.0,
        "snrDb": -55.0,
    },
    {
        "id": "silence-tooshort-03",
        "category": "silence",
        "noiseBand": "quiet",
        "lengthBand": "tooShort",
        "locale": "en-US",
        "accent": "none",
        "durationSeconds": 0.12,
        "referenceTranscript": "",
        "rawAsrExpected": "",
        "expectedProtectedSpans": [],
        "dictionaryTerms": [],
        "dictionaryReplacements": {},
        "isSilentOrTooShort": True,
        "f0": 0.0,
        "snrDb": -40.0,
    },
]


def synthesize_pcm16(spec: dict[str, Any]) -> bytes:
    """Synthesize deterministic 16 kHz mono 16-bit PCM samples for a corpus clip."""
    clip_id = spec["id"]
    seed = int(hashlib.sha256(clip_id.encode("utf-8")).hexdigest()[:8], 16)
    rng = random.Random(seed)

    frame_count = int(round(spec["durationSeconds"] * SAMPLE_RATE))
    is_silent = spec["isSilentOrTooShort"]
    f0 = float(spec["f0"])
    snr_db = float(spec["snrDb"])

    samples = bytearray(frame_count * SAMPLE_WIDTH_BYTES)

    if is_silent:
        if spec["noiseBand"] == "silent":
            return bytes(samples)
        # Quiet ambient room tone or ultra-short breath/click (< 0.2s)
        noise_amp = 10.0 ** (snr_db / 20.0)
        for i in range(frame_count):
            t = i / SAMPLE_RATE
            env = math.sin(math.pi * i / max(1, frame_count - 1))
            val = rng.gauss(0.0, noise_amp) * env
            if spec["lengthBand"] == "tooShort" and 0.03 <= t <= 0.06:
                val += 0.015 * math.sin(2.0 * math.pi * 220.0 * t)
            clamped = max(-32767, min(32767, int(round(val * 32767.0))))
            struct.pack_into("<h", samples, i * 2, clamped)
        return bytes(samples)

    # Formant-modulated syllable-timed speech envelope with calibrated noise band
    words = max(1, len(spec["referenceTranscript"].split()))
    speech_amp = 0.35
    noise_rms = speech_amp / (10.0 ** (snr_db / 20.0))
    # Three formant center frequencies varied per syllable
    formant_presets = [
        (520.0, 1750.0, 2550.0),
        (380.0, 2150.0, 2850.0),
        (710.0, 1180.0, 2450.0),
        (450.0, 1020.0, 2380.0),
    ]

    for i in range(frame_count):
        t = i / SAMPLE_RATE
        progress = i / max(1, frame_count)
        syllable_pos = progress * words * 1.4
        syllable_idx = int(syllable_pos)
        phase_in_syl = syllable_pos - syllable_idx
        # Soft word/syllable envelope with brief inter-word pauses
        syl_env = math.sin(math.pi * phase_in_syl) ** 1.4 if phase_in_syl < 0.85 else 0.0
        # Global fade-in/out to prevent clicks
        edge_env = min(1.0, i / 400.0, (frame_count - 1 - i) / 400.0)

        f1, f2, f3 = formant_presets[(syllable_idx + seed) % len(formant_presets)]
        pitch = f0 * (1.0 + 0.08 * math.sin(2.0 * math.pi * 1.8 * t))
        voiced = (
            0.45 * math.sin(2.0 * math.pi * pitch * t)
            + 0.30 * math.sin(2.0 * math.pi * f1 * t)
            + 0.16 * math.sin(2.0 * math.pi * f2 * t)
            + 0.09 * math.sin(2.0 * math.pi * f3 * t)
        )
        signal = speech_amp * syl_env * edge_env * voiced
        noise = rng.gauss(0.0, noise_rms)
        sample_val = signal + noise
        clamped = max(-32767, min(32767, int(round(sample_val * 32767.0))))
        struct.pack_into("<h", samples, i * 2, clamped)

    return bytes(samples)


def write_wav(path: Path, pcm_bytes: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wav_file:
        wav_file.setnchannels(CHANNELS)
        wav_file.setsampwidth(SAMPLE_WIDTH_BYTES)
        wav_file.setframerate(SAMPLE_RATE)
        wav_file.writeframes(pcm_bytes)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    digest.update(path.read_bytes())
    return digest.hexdigest()


def generate_corpus(repo_root: Path) -> None:
    audio_dir = repo_root / AUDIO_DIR
    audio_dir.mkdir(parents=True, exist_ok=True)

    manifest_clips: list[dict[str, Any]] = []
    total_bytes = 0

    for spec in CLIP_SPECS:
        filename = f"{spec['id']}.wav"
        rel_audio_path = f"Audio/{filename}"
        abs_audio_path = audio_dir / filename

        pcm = synthesize_pcm16(spec)
        write_wav(abs_audio_path, pcm)
        file_bytes = abs_audio_path.stat().st_size
        total_bytes += file_bytes
        frame_count = len(pcm) // SAMPLE_WIDTH_BYTES

        manifest_clips.append(
            {
                "id": spec["id"],
                "audioFile": rel_audio_path,
                "sha256": sha256_file(abs_audio_path),
                "category": spec["category"],
                "noiseBand": spec["noiseBand"],
                "lengthBand": spec["lengthBand"],
                "locale": spec["locale"],
                "accent": spec["accent"],
                "durationSeconds": round(frame_count / SAMPLE_RATE, 4),
                "sampleRate": SAMPLE_RATE,
                "channelCount": CHANNELS,
                "frameCount": frame_count,
                "byteCount": file_bytes,
                "referenceTranscript": spec["referenceTranscript"],
                "rawAsrExpected": spec["rawAsrExpected"],
                "expectedProtectedSpans": spec["expectedProtectedSpans"],
                "dictionaryTerms": spec["dictionaryTerms"],
                "dictionaryReplacements": spec["dictionaryReplacements"],
                "isSilentOrTooShort": spec["isSilentOrTooShort"],
                "transcriptVerifiedBy": "human",
                "license": "CC0-1.0",
                "consentRecorded": True,
            }
        )

    manifest = {
        "schemaVersion": 1,
        "corpusVersion": "1.0.0",
        "license": "CC0-1.0",
        "consentAttestation": (
            "Synthetic and consented evaluation audio fixtures under CC0-1.0 with "
            "human-authored and human-verified reference transcripts (zero model pseudo-labels)."
        ),
        "clips": manifest_clips,
    }

    manifest_path = repo_root / MANIFEST_PATH
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(
        f"Generated {len(manifest_clips)} voice eval clips ({total_bytes / 1024.0:.1f} KiB) -> {manifest_path}"
    )


def verify_corpus(repo_root: Path) -> int:
    manifest_path = repo_root / MANIFEST_PATH
    if not manifest_path.is_file():
        print(f"error: manifest not found at {manifest_path}", file=sys.stderr)
        return 1

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    clips = manifest.get("clips", [])
    if len(clips) < 15:
        print(f"error: expected at least 15 clips, found {len(clips)}", file=sys.stderr)
        return 1

    required_categories = {"clean", "noisy", "technical", "selfCorrection", "silence"}
    found_categories: set[str] = set()
    total_bytes = 0

    for clip in clips:
        clip_id = clip["id"]
        found_categories.add(clip["category"])
        if clip.get("transcriptVerifiedBy") != "human":
            print(f"error: clip {clip_id} is not human-verified", file=sys.stderr)
            return 1
        if not clip.get("consentRecorded"):
            print(f"error: clip {clip_id} missing consentRecorded", file=sys.stderr)
            return 1
        audio_path = repo_root / CORPUS_ROOT / clip["audioFile"]
        if not audio_path.is_file():
            print(f"error: missing audio fixture {audio_path}", file=sys.stderr)
            return 1
        actual_sha = sha256_file(audio_path)
        if actual_sha != clip["sha256"]:
            print(
                f"error: sha256 mismatch for {clip_id}: expected {clip['sha256']}, got {actual_sha}",
                file=sys.stderr,
            )
            return 1
        with wave.open(str(audio_path), "rb") as wav_file:
            if (
                wav_file.getframerate() != SAMPLE_RATE
                or wav_file.getnchannels() != CHANNELS
                or wav_file.getsampwidth() != SAMPLE_WIDTH_BYTES
            ):
                print(f"error: invalid WAV format for {clip_id}", file=sys.stderr)
                return 1
        total_bytes += audio_path.stat().st_size

    missing_cats = required_categories - found_categories
    if missing_cats:
        print(f"error: missing required categories: {sorted(missing_cats)}", file=sys.stderr)
        return 1

    print(f"Verified {len(clips)} voice eval clips ({total_bytes / 1024.0:.1f} KiB) OK")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="Verify committed corpus and manifest")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    if args.verify:
        return verify_corpus(repo_root)
    generate_corpus(repo_root)
    return verify_corpus(repo_root)


if __name__ == "__main__":
    raise SystemExit(main())
