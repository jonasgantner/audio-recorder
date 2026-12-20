"""Local, timestamp-preserving transcription worker for Audio Recorder.

Runs in the user's existing MLX Whisper/Silero environment. No audio uploads.
Progress is JSONL; transcript text is written only to the requested result file.
"""
import argparse
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import wave

os.umask(0o077)
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
child = None


def emit(stage, progress):
    print(json.dumps({"stage": stage, "progress": progress}), flush=True)


def cancel(_signal, _frame):
    if child is not None and child.poll() is None:
        child.terminate()
    raise SystemExit(130)


def convert(source, destination, channel):
    global child
    args = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-i", str(source), "-vn"]
    if channel is not None:
        args += ["-af", f"pan=mono|c0=c{channel}"]
    args += ["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-y", str(destination)]
    child = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    _, error = child.communicate()
    status = child.returncode
    child = None
    if status:
        raise RuntimeError("Audio conversion failed: " + error.decode(errors="replace")[-1200:])


def overlap(start, end, speech):
    return any(min(end, item["end"]) - max(start, item["start"]) > 0 for item in speech)


def json_safe_diagnostics(value):
    """Whisper confidence scores may be NaN; unavailable diagnostics are JSON null."""
    if isinstance(value, float) and not math.isfinite(value):
        return None
    if isinstance(value, dict):
        return {key: json_safe_diagnostics(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_safe_diagnostics(item) for item in value]
    return value


def write_result(output, destination):
    # Keep transcript timestamps strict; only optional raw diagnostics may be null.
    document = {**output, "raw_chunks": json_safe_diagnostics(output.get("raw_chunks", []))}
    payload = json.dumps(document, ensure_ascii=False, indent=2, allow_nan=False)
    temporary = destination.with_suffix(".partial")
    temporary.write_text(payload, encoding="utf-8")
    temporary.replace(destination)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("input", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--language", default="de")
    parser.add_argument("--channels", type=int, default=1)
    parser.add_argument("--labels", default='["Microphone"]')
    parser.add_argument("--model", default="mlx-community/whisper-large-v3-mlx")
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    emit("Loading local transcription engine", 0)
    import numpy as np
    import torch
    import mlx_whisper
    from silero_vad import load_silero_vad, get_speech_timestamps
    torch.set_num_threads(1)
    vad = load_silero_vad()
    labels = json.loads(args.labels)
    count = 2 if args.channels == 2 else 1
    results, raw_chunks, language = [], [], args.language
    for channel in range(count):
        emit(f"Preparing {labels[min(channel, len(labels)-1)]}", channel / count)
        converted = args.output.parent / f"channel-{channel}.wav"
        convert(args.input, converted, channel if count == 2 else None)
        with wave.open(str(converted), "rb") as audio:
            total = audio.getnframes()
            chunk_frames = 16000 * 300
            chunks = max(1, math.ceil(total / chunk_frames))
            for index in range(chunks):
                offset = audio.tell() / 16000
                samples = np.frombuffer(audio.readframes(chunk_frames), dtype="<i2").astype(np.float32) / 32768
                if not len(samples):
                    continue
                emit(f"Transcribing {labels[min(channel,len(labels)-1)]} · part {index+1}/{chunks}", (channel + index/chunks) / count)
                speech = get_speech_timestamps(torch.from_numpy(samples), vad, sampling_rate=16000,
                                              threshold=0.3, min_speech_duration_ms=250,
                                              min_silence_duration_ms=500, return_seconds=True)
                if not speech:
                    continue
                options = dict(path_or_hf_repo=args.model, word_timestamps=True, verbose=False)
                if args.language != "auto":
                    options["language"] = args.language
                result = mlx_whisper.transcribe(samples, **options)
                language = result.get("language", language)
                raw_chunks.append({"source": labels[min(channel,len(labels)-1)], "offset": offset, "result": result})
                for segment in result.get("segments", []):
                    start = max(0, min(float(segment["start"]), len(samples)/16000))
                    end = max(start, min(float(segment["end"]), len(samples)/16000))
                    text = str(segment.get("text", "")).strip()
                    if not text or end <= start or not overlap(start, end, speech) or float(segment.get("no_speech_prob", 0)) > .85:
                        continue
                    voiced = [item for item in speech if min(end,item["end"]) > max(start,item["start"])]
                    # Whisper can attach an early context start to a whole paragraph.
                    # Keep a short preroll, while seeking remains on the original file.
                    start = max(start, max(0, min(item["start"] for item in voiced)-.10))
                    results.append({"start": round(offset+start,3), "end": round(offset+end,3),
                                    "text": text, "source": labels[min(channel,len(labels)-1)]})
    results.sort(key=lambda item: (item["start"], item["source"]))
    output = {"language": language, "model": args.model, "segments": results, "raw_chunks": raw_chunks}
    write_result(output, args.output)
    emit("Finished", 1)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr, flush=True)
        sys.exit(1)
