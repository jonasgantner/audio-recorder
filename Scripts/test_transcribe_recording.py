import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("worker", Path(__file__).with_name("transcribe_recording.py"))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class SerializationTests(unittest.TestCase):
    def test_nonfinite_confidence_is_null_and_text_and_timestamps_are_preserved(self):
        segment = {"start": 0.25, "end": 1.5, "text": "NaN Infinity – Überprüfung", "source": "Mic"}
        raw = {"segments": [{**segment, "avg_logprob": float("nan"),
                             "scores": [float("inf"), float("-inf"), -0.5]}]}
        output = {"language": "de", "model": "test", "segments": [segment], "raw_chunks": [raw]}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "result.json"
            worker.write_result(output, path)
            def reject_constant(value):
                raise AssertionError("Nonstandard JSON constant: " + value)
            result = json.loads(path.read_text(), parse_constant=reject_constant)
        self.assertEqual(result["segments"], [segment])
        self.assertIsNone(result["raw_chunks"][0]["segments"][0]["avg_logprob"])
        self.assertEqual(result["raw_chunks"][0]["segments"][0]["scores"], [None, None, -0.5])

    def test_nonfinite_transcript_timestamp_is_rejected_without_replacing_result(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "result.json"
            path.write_text("previous valid result")
            with self.assertRaises(ValueError):
                worker.write_result({"segments": [{"start": float("nan")}], "raw_chunks": []}, path)
            self.assertEqual(path.read_text(), "previous valid result")


if __name__ == "__main__":
    unittest.main()
