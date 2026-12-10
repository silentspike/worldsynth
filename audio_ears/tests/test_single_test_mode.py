"""`--suite fx_distortion --test T`: the recordings of T alone."""
import pytest

from audio_ears.suites import fx_distortion
from audio_ears.suites.table import one_test_of_a_suite


def test_fx_distortion_takes_one_test():
    assert one_test_of_a_suite("fx_distortion", "Shaper-Switch")


def test_fx_distortion_records_only_what_the_test_needs():
    needed = fx_distortion.recordings_for({"Shaper-Switch"})
    assert needed == set(fx_distortion.RECORDINGS["Shaper-Switch"])
    assert "dist_shaper_switch" in needed
    assert not any(name.startswith("dist_plain_") for name in needed)
    assert fx_distortion.recordings_for(None) is None


def test_fx_distortion_names_an_unknown_test():
    with pytest.raises(ValueError, match="no test Shaper-Swich"):
        fx_distortion.recordings_for({"Shaper-Swich"})
