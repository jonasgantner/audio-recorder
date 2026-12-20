"""Read-only verification of this project's local fixture capture (requires numpy)."""
from pathlib import Path
import argparse, json, wave
import numpy as np

parser = argparse.ArgumentParser()
parser.add_argument('recording', type=Path)
parser.add_argument('--from-second', type=float, default=100)
parser.add_argument('--to-second', type=float, default=110)
args = parser.parse_args()
with wave.open(str(args.recording), 'rb') as audio:
    assert audio.getnchannels() == 2 and audio.getframerate() == 48000 and audio.getsampwidth() == 2
    frames = audio.getnframes()
    start = min(int(args.from_second * 48000), max(0, frames-48000))
    count = min(int((args.to_second-args.from_second)*48000), frames-start)
    audio.setpos(start)
    data = np.frombuffer(audio.readframes(count), dtype='<i2').reshape(-1, 2).astype(np.float64)/32768
    window = np.hanning(len(data))
    spectrum = np.abs(np.fft.rfft(data*window[:, None], axis=0))
    bins = np.fft.rfftfreq(len(data), 1/48000)
    def tone(hz, channel):
        return float(np.max(spectrum[np.abs(bins-hz)<2, channel]))
    selected = tone(660, 1)
    excluded = tone(1100, 1)
    result = {
        'path': str(args.recording), 'duration_seconds': frames/48000,
        'sample_rate': 48000, 'channels': 2, 'bits_per_sample': 16,
        'analysis_start_seconds': start/48000, 'analysis_seconds': len(data)/48000,
        'rms_db': [float(20*np.log10(max(1e-15,x))) for x in np.sqrt(np.mean(data*data, axis=0))],
        'peak_db': [float(20*np.log10(max(1e-15,x))) for x in np.max(np.abs(data), axis=0)],
        'full_scale_samples_in_window': [int(x) for x in np.sum(np.abs(data)>=32767/32768, axis=0)],
        'excluded_to_selected_tone_db_in_right': float(20*np.log10(max(1e-15,excluded)/max(1e-15,selected))),
        'dominant_hz_in_right': float(bins[np.argmax(spectrum[:,1])]),
    }
print(json.dumps(result, indent=2))
assert selected > 1, 'Selected application audio missing'
assert result['excluded_to_selected_tone_db_in_right'] < -70, 'Excluded app leaked into capture'
assert abs(result['dominant_hz_in_right']-660) < 1, 'Sample-rate/timing error'
