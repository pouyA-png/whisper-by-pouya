"""Speech detector (Silero VAD, ONNX). Keeps noise and silence away from Whisper,
which would otherwise invent text such as "Thank you." on a fan or keyboard noise."""
import os

import numpy as np

MODEL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "models", "silero_vad.onnx")
_sess = None


def _session():
    global _sess
    if _sess is None:
        import onnxruntime as ort
        opts = ort.SessionOptions()
        opts.inter_op_num_threads = opts.intra_op_num_threads = 1
        _sess = ort.InferenceSession(MODEL, sess_options=opts, providers=["CPUExecutionProvider"])
    return _sess


def speech_seconds(audio, threshold=0.5):
    """Seconds of 16 kHz float audio that Silero classifies as speech."""
    sess = _session()
    state = np.zeros((2, 1, 128), dtype=np.float32)
    context = np.zeros((1, 64), dtype=np.float32)
    sr = np.array(16000, dtype=np.int64)
    n = len(audio) // 512
    speech = 0
    for i in range(n):
        chunk = audio[i * 512:(i + 1) * 512].reshape(1, -1).astype(np.float32)
        x = np.concatenate([context, chunk], axis=1)
        out, state = sess.run(None, {"input": x, "state": state, "sr": sr})
        context = chunk[:, -64:]
        if out[0][0] > threshold:
            speech += 1
    return speech * 512 / 16000
