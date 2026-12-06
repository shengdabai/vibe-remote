"""Verified consumer IR pulse-pattern encoders for Xiaomi/Redmi TV, AUX (Electra), and Panasonic ACs."""
from __future__ import annotations

XIAOMI_TV_FREQ_HZ = 38000
AUX_AC_FREQ_HZ = 38000
PANASONIC_AC_FREQ_HZ = 36700

_XIAOMI_TV_FRAMES: dict[str, tuple[list[int], int]] = {
    "power": (
        [
            987, 608, 587, 589, 587, 1471, 587, 1471, 587, 589, 587, 1471,
            587, 589, 587, 1471, 587, 589, 587, 1471, 587, 1471, 586,
        ],
        10765,
    ),
    "home": (
        [
            987, 608, 587, 1177, 587, 589, 587, 883, 587, 1177, 587, 589,
            587, 589, 587, 1471, 587, 883, 587, 589, 587, 1471, 586,
        ],
        12529,
    ),
    "ok": (
        [
            987, 608, 587, 1177, 587, 589, 587, 883, 587, 1177, 587, 589,
            587, 589, 587, 1471, 587, 883, 587, 589, 587, 1471, 586,
        ],
        12529,
    ),
    "up": (
        [
            988, 609, 587, 1177, 587, 589, 587, 883, 587, 1177, 587, 589,
            587, 589, 587, 883, 587, 883, 587, 1177, 587, 1471, 586,
        ],
        13998,
    ),
    "down": (
        [
            988, 609, 587, 1177, 587, 589, 587, 883, 587, 1177, 587, 589,
            587, 589, 587, 883, 587, 1177, 587, 1177, 587, 589, 586,
        ],
        13116,
    ),
    "left": (
        [
            988, 609, 586, 1177, 587, 589, 587, 883, 586, 1177, 587, 589,
            587, 589, 586, 1177, 587, 1471, 586, 883, 587, 883, 586,
        ],
        12528,
    ),
    "right": (
        [
            988, 609, 587, 1177, 587, 589, 587, 882, 587, 1177, 587, 589,
            587, 589, 587, 1471, 586, 588, 588, 589, 587, 1177, 587,
        ],
        13116,
    ),
    "more": (
        [
            987, 609, 586, 1177, 587, 589, 587, 883, 586, 1177, 587, 589,
            586, 588, 588, 883, 586, 589, 587, 1177, 587, 1177, 587,
        ],
        13117,
    ),
}


def _encode_bytes_lsb(
    data: bytes,
    hdr_mark: int,
    hdr_space: int,
    bit_mark: int,
    one_space: int,
    zero_space: int,
    end_gap: int,
) -> list[int]:
    pulses: list[int] = [hdr_mark, hdr_space]
    for byte in data:
        for bit in range(8):
            pulses.append(bit_mark)
            pulses.append(one_space if ((byte >> bit) & 1) else zero_space)
    pulses.append(bit_mark)
    pulses.append(end_gap)
    return pulses


def encode_xiaomi_tv_ir(key: str = "power", repeats: int = 4) -> tuple[int, list[int]]:
    """Encode a Xiaomi / Redmi TV IR key into (freq_hz, pulse_durations_us)."""
    normalized = (key or "").strip().lower()
    if normalized not in _XIAOMI_TV_FRAMES:
        raise ValueError(f"Unsupported Xiaomi TV IR key: {key}")
    frame, gap = _XIAOMI_TV_FRAMES[normalized]
    rep = max(1, min(int(repeats), 8))
    pattern: list[int] = []
    for _ in range(rep):
        pattern.extend(frame)
        pattern.append(gap)
    return XIAOMI_TV_FREQ_HZ, pattern


_AUX_MODES = {
    "auto": 0b000,
    "cool": 0b001,
    "dry": 0b010,
    "heat": 0b100,
    "fan": 0b110,
}

_AUX_FANS = {
    "auto": 0b101,
    "low": 0b011,
    "med": 0b010,
    "high": 0b001,
}


def build_aux_ac_state(
    power: bool,
    mode: str = "cool",
    temp: int = 26,
    fan: str = "auto",
    swing_v: bool = False,
    swing_h: bool = False,
) -> bytes:
    """Build the 13-byte AUX / Electra AC state payload matching IRremoteESP8266."""
    mode_key = mode.strip().lower()
    fan_key = fan.strip().lower()
    if mode_key not in _AUX_MODES:
        raise ValueError(f"Unsupported AUX mode: {mode}")
    if fan_key not in _AUX_FANS:
        raise ValueError(f"Unsupported AUX fan speed: {fan}")
    clamped_temp = max(16, min(32, int(temp)))

    raw = bytearray(13)
    raw[0] = 0xC3
    swing_v_bits = 0b000 if swing_v else 0b111
    swing_h_bits = 0b000 if swing_h else 0b111
    raw[1] = (swing_v_bits & 0x07) | (((clamped_temp - 8) & 0x1F) << 3)
    raw[2] = (swing_h_bits & 0x07) << 5
    raw[4] = (_AUX_FANS[fan_key] & 0x07) << 5
    raw[6] = (_AUX_MODES[mode_key] & 0x07) << 5
    raw[9] = (1 << 5) if power else 0
    raw[11] = 0x08  # kElectraAcLightToggleOff
    raw[12] = sum(raw[:12]) & 0xFF
    return bytes(raw)


def encode_aux_ac_ir(
    power: bool,
    mode: str = "cool",
    temp: int = 26,
    fan: str = "auto",
    swing_v: bool = False,
    swing_h: bool = False,
) -> tuple[int, list[int]]:
    """Encode an AUX (Electra) AC state frame into (freq_hz, pulse_durations_us)."""
    state = build_aux_ac_state(
        power=power,
        mode=mode,
        temp=temp,
        fan=fan,
        swing_v=swing_v,
        swing_h=swing_h,
    )
    pattern = _encode_bytes_lsb(
        state,
        hdr_mark=9166,
        hdr_space=4470,
        bit_mark=646,
        one_space=1647,
        zero_space=547,
        end_gap=15000,
    )
    return AUX_AC_FREQ_HZ, pattern


_PANASONIC_MODES = {
    "auto": 0,
    "dry": 2,
    "cool": 3,
    "heat": 4,
    "fan": 6,
}

_PANASONIC_FANS = {
    "min": 0,
    "low": 1,
    "med": 2,
    "high": 3,
    "max": 4,
    "auto": 7,
}

_PANASONIC_SWING_V = {
    "auto": 0xF,
    "highest": 0x1,
    "high": 0x2,
    "middle": 0x3,
    "low": 0x4,
    "lowest": 0x5,
}

_PANASONIC_MODELS = {
    "jke": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x0E, 0xE0, 0x00, 0x00, 0x81, 0x00, 0x00, 0x00]),
    "dke": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x06, 0xE0, 0x00, 0x00, 0x81, 0x00, 0x00, 0x00]),
    "rkr": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x0E, 0xE0, 0x00, 0x00, 0x89, 0x00, 0x00, 0x00]),
    "lke": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x0E, 0xE0, 0x00, 0x00, 0x81, 0x00, 0x00, 0x00]),
    "nke": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x06, 0xE0, 0x00, 0x00, 0x89, 0x00, 0x00, 0x00]),
    "ckp": bytes([0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x06, 0x02, 0x20, 0xE0, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
}
PANASONIC_MODELS = tuple(_PANASONIC_MODELS.keys())


def build_panasonic_ac_state(
    power: bool,
    mode: str = "cool",
    temp: int = 26,
    fan: str = "auto",
    swing_v: str = "auto",
    model: str = "dke",
) -> bytes:
    """Build the 27-byte Panasonic AC state payload matching IRremoteESP8266."""
    mode_key = mode.strip().lower()
    fan_key = fan.strip().lower()
    swing_key = swing_v.strip().lower()
    model_key = model.strip().lower()
    if mode_key not in _PANASONIC_MODES:
        raise ValueError(f"Unsupported Panasonic mode: {mode}")
    if fan_key not in _PANASONIC_FANS:
        raise ValueError(f"Unsupported Panasonic fan speed: {fan}")
    if swing_key not in _PANASONIC_SWING_V:
        raise ValueError(f"Unsupported Panasonic swing_v: {swing_v}")
    if model_key not in _PANASONIC_MODELS:
        raise ValueError(f"Unsupported Panasonic model: {model}")

    state = bytearray(_PANASONIC_MODELS[model_key])
    mode_code = _PANASONIC_MODES[mode_key]
    effective_temp = 27 if mode_key == "fan" else max(16, min(30, int(temp)))
    state[13] = ((mode_code & 0x07) << 4) | (1 if power else 0)
    state[14] = (effective_temp & 0x1F) << 1
    fan_nibble = (_PANASONIC_FANS[fan_key] + 3) & 0x0F
    swing_nibble = _PANASONIC_SWING_V[swing_key] & 0x0F
    state[16] = (fan_nibble << 4) | swing_nibble
    state[26] = (0xF4 + sum(state[:26])) & 0xFF
    return bytes(state)


def encode_panasonic_ac_ir(
    power: bool,
    mode: str = "cool",
    temp: int = 26,
    fan: str = "auto",
    swing_v: str = "auto",
    model: str = "dke",
) -> tuple[int, list[int]]:
    """Encode a 27-byte Panasonic AC frame into (freq_hz, pulse_durations_us)."""
    state = build_panasonic_ac_state(
        power=power,
        mode=mode,
        temp=temp,
        fan=fan,
        swing_v=swing_v,
        model=model,
    )
    sec1 = _encode_bytes_lsb(
        state[:8],
        hdr_mark=3456,
        hdr_space=1728,
        bit_mark=432,
        one_space=1296,
        zero_space=432,
        end_gap=10000,
    )
    sec2 = _encode_bytes_lsb(
        state[8:],
        hdr_mark=3456,
        hdr_space=1728,
        bit_mark=432,
        one_space=1296,
        zero_space=432,
        end_gap=15000,
    )
    return PANASONIC_AC_FREQ_HZ, sec1 + sec2
