"""Stimuli — signal generators and synth-command patterns."""
from .tones import sine, multisine, chirp, sweep_log
from .noise import white_noise, pink_noise, noise_burst
from .impulse import impulse, step, click_train
from .musical import play_note, play_chord, play_scale, play_arp, CHORDS
from .modulation import param_ramp, param_step, lfo_sine, envelope_adsr
from .speech import synthetic_vowel, vowel_sequence, VOWEL_FORMANTS
