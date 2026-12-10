(function() {
  var bridge = window.__bridge;
  if (!bridge) { console.error('No bridge'); return; }
  var sr = 44100;
  var bufLen = 512;
  var waveform = new Float32Array(bufLen);
  var fft = new Float32Array(bufLen);
  var phase = 0;

  // Harmonics for a rich sawtooth-like tone (fundamental + overtones)
  var harmonics = [
    { freq: 440, amp: 0.5 },
    { freq: 880, amp: 0.25 },
    { freq: 1320, amp: 0.15 },
    { freq: 1760, amp: 0.1 },
    { freq: 2200, amp: 0.07 },
    { freq: 3080, amp: 0.04 },
    { freq: 4400, amp: 0.02 }
  ];

  setInterval(function() {
    var t = Date.now() / 1000;
    phase += bufLen / sr;

    // --- Waveform: time-varying multi-harmonic signal (drives Oscilloscope) ---
    var lfoFreq = 440 + Math.sin(t * 0.3) * 40; // slow pitch drift
    var lfoAmp = 0.5 + Math.sin(t * 0.7) * 0.2;  // amplitude modulation
    for (var i = 0; i < bufLen; i++) {
      var sample = 0;
      for (var h = 0; h < harmonics.length; h++) {
        var ratio = harmonics[h].freq / 440;
        sample += Math.sin(2 * Math.PI * lfoFreq * ratio * (phase + i / sr)) * harmonics[h].amp;
      }
      waveform[i] = sample * lfoAmp;
    }

    // --- FFT: realistic spectrum with harmonics + noise floor (drives Spectrum) ---
    var filterSweep = 3000 + Math.sin(t * 0.4) * 2000; // filter cutoff sweep
    for (var bin = 0; bin < bufLen; bin++) {
      var freq = (bin / bufLen) * (sr / 2);
      var val = 0.0005; // noise floor

      // Add harmonic peaks
      for (var h = 0; h < harmonics.length; h++) {
        var hFreq = lfoFreq * (harmonics[h].freq / 440);
        var d = Math.abs(freq - hFreq);
        if (d < 150) {
          val += Math.exp(-d * d / 600) * harmonics[h].amp * 0.9;
        }
      }

      // Apply filter envelope (low-pass shape)
      if (freq > filterSweep) {
        var rolloff = Math.exp(-(freq - filterSweep) / 800);
        val *= rolloff;
      }

      fft[bin] = val;
    }

    // --- Audio level: pulsing RMS (drives SignalFlow particles) ---
    var level = 0.3 + Math.sin(t * 0.5) * 0.15 + Math.sin(t * 1.3) * 0.05;
    var peak = Math.min(level * 1.3, 1.0);

    bridge._receiveMetering({
      waveform: waveform,
      fft: fft,
      level: [level, level * 0.95],
      peak: [peak, peak * 0.95],
      cpu: 0.12 + Math.sin(t * 2) * 0.05
    });
  }, 16);
  console.log('Test signal: all components animated (OSC + Spectrum + SignalFlow)');
})();
