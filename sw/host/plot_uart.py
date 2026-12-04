#!/usr/bin/env python3
"""
plot_uart.py - capture the LMS demo from the Zybo's UART and plot it

    python plot_uart.py COM5                  (Windows; the Zybo's serial port)
    python plot_uart.py /dev/ttyUSB1
    python plot_uart.py --file log.txt        (a terminal log saved earlier)

The board prints the test results, then:
    BEGIN_LMS <n> <fs>
    d,e,s          one line per sample: noisy input, cleaned output, clean signal (Q1.15)
    END_LMS
Outputs (in results/lms/):
    lms_demo.png   noisy vs cleaned vs clean, plus the remaining noise over time
    noisy.wav, cleaned.wav, clean.wav   (listen to the difference)
    board_log.txt  everything the board printed
Needs: pip install pyserial matplotlib
"""
import os
import sys
import wave
import struct


def read_lines(args):
    if args[0] == '--file':
        with open(args[1]) as f:
            for line in f:
                yield line.rstrip('\r\n')
        return
    import serial                                    # pyserial
    import time
    port = serial.Serial(args[0], 115200, timeout=1)
    print(f'listening on {args[0]} at 115200 baud: run the board app now (waits up to 10 min, Ctrl+C to stop) ...')
    started, last = False, time.time()
    while True:
        raw = port.readline()
        if not raw:
            limit = 20 if started else 600         # 20 s gap once data flows, 10 min before
            if time.time() - last > limit:
                print(f'timeout: nothing received for {limit} s')
                return
            continue
        started, last = True, time.time()
        line = raw.decode(errors='replace').rstrip('\r\n')
        yield line
        if line.startswith('END_LMS'):
            return


def save_wav(path, samples, fs):
    with wave.open(path, 'wb') as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(int(fs))
        w.writeframes(b''.join(struct.pack('<h', v) for v in samples))


def main(args):
    if not args:
        print(__doc__)
        return 1
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'results', 'lms')
    os.makedirs(out, exist_ok=True)
    log, d, e, s = [], [], [], []
    fs, inside = 8000.0, False
    for line in read_lines(args):
        log.append(line)
        if line.startswith('BEGIN_LMS'):
            parts = line.split()
            fs = float(parts[2])
            inside = True
            continue
        if line.startswith('END_LMS'):
            break
        if inside:
            try:
                a, b, c = (int(v) for v in line.split(','))
            except ValueError:
                continue
            d.append(a); e.append(b); s.append(c)
        else:
            print(line)                                   # test results, live
    with open(os.path.join(out, 'board_log.txt'), 'w') as f:
        f.write('\n'.join(log) + '\n')
    if not d:
        print('no LMS data received')
        return 1

    n = len(d)
    print(f'received {n} samples at {fs:.0f} Hz')
    for name, sig in (('noisy', d), ('cleaned', e), ('clean', s)):
        save_wav(os.path.join(out, f'{name}.wav'), sig, fs)

    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    t = [k / fs * 1000 for k in range(n)]                  # ms
    q = 1 / 32768
    z = range(max(0, n - int(0.025 * fs)), n)               # last 25 ms (filter has learned)
    fig, ax = plt.subplots(3, 1, figsize=(11, 8))
    ax[0].plot([t[k] for k in z], [d[k] * q for k in z], lw=0.8, color='0.55', label='noisy input d(n)')
    ax[0].plot([t[k] for k in z], [s[k] * q for k in z], lw=1.4, color='C0', label='clean signal s(n)')
    ax[0].set_title('Microphone signal: 440 Hz tone + noise (last 25 ms)')
    ax[1].plot([t[k] for k in z], [e[k] * q for k in z], lw=1.0, color='C1', label='cleaned output e(n) (SIMD processor)')
    ax[1].plot([t[k] for k in z], [s[k] * q for k in z], lw=1.4, color='C0', ls='--', label='clean signal s(n)')
    ax[1].set_title('After LMS noise cancelling on the SIMD processor (same 25 ms)')
    ax[1].set_xlabel('time (ms)')
    # remaining noise power, 256-sample windows
    win = 256
    rem = []
    for k in range(0, n - win + 1, win):
        p_in = sum(((d[i] - s[i]) * q) ** 2 for i in range(k, k + win)) / win
        p_out = sum(((e[i] - s[i]) * q) ** 2 for i in range(k, k + win)) / win
        rem.append((t[k + win // 2], p_in, p_out))
    import math
    ax[2].plot([r[0] for r in rem], [10 * math.log10(max(r[1], 1e-12)) for r in rem], 'o-', label='noise before')
    ax[2].plot([r[0] for r in rem], [10 * math.log10(max(r[2], 1e-12)) for r in rem], 'o-', label='noise after')
    ax[2].set_ylabel('power (dB)')
    ax[2].set_title('Remaining noise: the filter learns within the first few hundred samples')
    ax[2].set_xlabel('time (ms)')
    for a in ax:
        a.legend(loc='upper right', fontsize=8)
        a.grid(alpha=0.3)
    fig.tight_layout()
    png = os.path.join(out, 'lms_demo.png')
    fig.savefig(png, dpi=150)
    print(f'saved {png} and noisy/cleaned/clean .wav in {out}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
