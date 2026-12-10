#!/usr/bin/env bash
# Every instruction of the given binaries lies within x86-64-v3 (#546), the
# level the build targets: no AVX-512 (zmm and mask registers, broadcasts,
# EVEX-only instructions), no GFNI, AES, PCLMULQDQ, SHA, AVX-VNNI or ADX. A
# CPU of that level dies of SIGILL on any of them.
#
#   scripts/check-isa.sh zig-out/bin/worldsynth zig-out/lib/worldsynth.clap
#   scripts/check-isa.sh --self-test    # the check finds what it looks for
#
# Exit 0 when every binary is clean, 1 when one is not, 2 on a usage error.
set -euo pipefail

# Operands only AVX-512 has, and the mnemonics beyond x86-64-v3 (AT&T syntax,
# as objdump prints them).
OPERANDS='%zmm[0-9]|%k[0-7]|[{]1to[0-9]+[}]'
MNEMONICS='^(v?gf2p8[a-z0-9]*|v?aes[a-z0-9]*|v?pclmul[a-z0-9]*|sha1[a-z0-9]*|sha256[a-z0-9]*|vpdpbusds?|vpdpwssds?|adcx|adox|k(mov|and|andn|or|xor|xnor|not|shift[lr]|add|test|ortest|unpck)[bwdq]?[a-z]*|vpternlog[dq]|vperm[it]2[a-z]+|vp?compress[a-z]+|vp?expand[a-z]+|vpconflict[dq]|vplzcnt[dq]|vrcp14[a-z]+|vrsqrt14[a-z]+|vgetexp[a-z]+|vgetmant[a-z]+|vrndscale[a-z]+|vscalef[a-z]+|vfixupimm[a-z]+|vrange[a-z]+|vreduce[a-z]+|vfpclass[a-z]+|vpmovm2[bwdq]|vpmov[bwdq]2m|vpmovu?s?[qdw][bwd]|valign[dq]|vdbpsadbw|vpshufbitqmb|vpopcnt[bwdq]|vpshl?d?v?[wdq]|vpmadd52[lh]uq)$'

# Code that runs only once the CPU was asked for what it uses (#556): the
# SHA-256 object cas.zig takes when CPUID shows the SHA extension. Exempt by
# function and by mnemonic together: SHA anywhere else, or anything else in
# these functions, is still found.
DISPATCHED_FUNCS='^(worldsynth_sha256_ni|crypto[.]sha2[.].*)$'
DISPATCHED_MNEMONICS='^sha256(rnds2|msg1|msg2)$'

# The instructions of a binary beyond x86-64-v3, counted by mnemonic.
# With `exempt` as the second argument: those the dispatched code holds.
beyond() {
    objdump -d --no-show-raw-insn "$1" \
        | awk -F'\t' -v ops="$OPERANDS" -v mn="$MNEMONICS" -v dfn="$DISPATCHED_FUNCS" \
              -v dmn="$DISPATCHED_MNEMONICS" -v want="${2:-}" '
            # The function the instructions below belong to.
            /^[0-9a-f]+ <.*>:$/ { fn = $0; sub(/^[0-9a-f]+ </, "", fn); sub(/>:$/, "", fn); next }
            NF >= 2 && $1 ~ /^ *[0-9a-f]+:$/ {
                n = split($2, w, " "); m = w[1]
                # A prefix or an encoding hint ({vex}, {evex}) stands before the mnemonic.
                if (m ~ /^(lock|rep|repz|repnz|data16|addr32|notrack|bnd|[{][a-z0-9]+[}])$/ && n >= 2) m = w[2]
                if (!(m ~ mn || $2 ~ ops)) next
                exempt = (m ~ dmn && fn ~ dfn)
                if ((want == "exempt") == exempt) print m
            }' \
        | sort | uniq -c | sort -rn
}

count() {
    objdump -d --no-show-raw-insn "$1" | awk -F'\t' 'NF >= 2 && $1 ~ /^ *[0-9a-f]+:$/' | wc -l
}

self_test() {
    local dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/check-isa.XXXXXX")
    trap 'rm -rf "$dir"' RETURN
    local failed=0
    # Each of these must be found ...
    local forbidden=(
        'vpaddd %zmm0,%zmm1,%zmm2'
        'vaddps %ymm0,%ymm1,%ymm2{%k1}'
        'kmovw %k1,%eax'
        'vpternlogd $0xff,%ymm0,%ymm1,%ymm2'
        'vaddps (%rax){1to8},%ymm1,%ymm2'
        'gf2p8affineqb $0,%xmm0,%xmm1'
        'aesenc %xmm0,%xmm1'
        'vpclmulqdq $0,%ymm0,%ymm1,%ymm2'
        'sha256rnds2 %xmm0,%xmm1,%xmm2'
        '{vex} vpdpbusd %ymm0,%ymm1,%ymm2'
        'adcx %rax,%rbx'
        'vplzcntd %ymm0,%ymm1'
        # SHA outside the dispatched functions, and AVX-512 inside one.
        $'some_function:\nsha256rnds2 %xmm0,%xmm1,%xmm2'
        $'worldsynth_sha256_ni:\nvpaddd %zmm0,%zmm1,%zmm2'
    )
    # ... and none of these, all within x86-64-v3.
    local allowed=(
        'vfmadd231ps %ymm0,%ymm1,%ymm2'
        'vpgatherdd %ymm0,(%rax,%ymm1,4),%ymm2'
        'vpermps %ymm0,%ymm1,%ymm2'
        'shlx %rax,%rbx,%rcx'
        'andn %rax,%rbx,%rcx'
        'lzcnt %rax,%rbx'
        'movbe (%rax),%rbx'
        'vcvtph2ps %xmm0,%ymm1'
        'popcnt %rax,%rbx'
        'lock cmpxchg16b (%rax)'
        'vbroadcastss %xmm0,%ymm1'
        'vpmovzxbd %xmm0,%ymm1'
        'vpsllvd %ymm0,%ymm1,%ymm2'
        # SHA where cas.zig calls it only after CPUID showed it (#556).
        $'worldsynth_sha256_ni:\nsha256rnds2 %xmm0,%xmm1,%xmm2\nsha256msg1 %xmm0,%xmm1\nsha256msg2 %xmm0,%xmm1'
    )
    local insn
    for insn in "${forbidden[@]}"; do
        printf '%s\n' "$insn" | as -o "$dir/x.o" - 2>"$dir/as.log" || { echo "self-test: the assembler refused '$insn': $(head -1 "$dir/as.log")"; failed=1; continue; }
        if [ -z "$(beyond "$dir/x.o")" ]; then
            echo "self-test: not found: $insn"
            failed=1
        fi
    done
    for insn in "${allowed[@]}"; do
        printf '%s\n' "$insn" | as -o "$dir/x.o" - 2>"$dir/as.log" || { echo "self-test: the assembler refused '$insn': $(head -1 "$dir/as.log")"; failed=1; continue; }
        local hit
        hit=$(beyond "$dir/x.o")
        if [ -n "$hit" ]; then
            echo "self-test: taken for beyond x86-64-v3: $insn ($hit)"
            failed=1
        fi
    done
    if [ "$failed" -ne 0 ]; then
        return 1
    fi
    echo "self-test: ${#forbidden[@]} instructions beyond x86-64-v3 found, ${#allowed[@]} within it passed"
}

if [ "$#" -eq 0 ]; then
    echo "usage: $0 BINARY... | --self-test" >&2
    exit 2
fi
if [ "$1" = "--self-test" ]; then
    self_test
    exit $?
fi

status=0
for bin in "$@"; do
    if [ ! -f "$bin" ]; then
        echo "$bin: no such file"
        status=1
        continue
    fi
    found=$(beyond "$bin")
    exempt=$(beyond "$bin" exempt | awk '{ n += $1 } END { print n + 0 }')
    if [ -n "$found" ]; then
        echo "$bin: instructions beyond x86-64-v3:"
        echo "$found" | head -20
        status=1
    else
        echo "$bin: $(count "$bin") instructions, all within x86-64-v3 (beside $exempt of SHA in the code taken after CPUID shows it)"
    fi
done
exit "$status"
