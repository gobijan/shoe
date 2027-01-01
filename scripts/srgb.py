#!/usr/bin/env python3

import argparse
import math


def srgb_to_linear(f: float) -> float:
    assert(f >= 0 and f <= 1.0)

    if f <= 0.04045:
        return f / 12.92

    return math.pow((f + 0.055) / 1.055, 2.4)


def linear_to_srgb(f: float) -> float:
    if f < 0.0031308:
        return f * 12.92

    return 1.055 * math.pow(f, 1 / 2.4) - 0.055


def gamma22_to_linear(f: float) -> float:
    assert(f >= 0 and f <= 1.0)
    return math.pow(f, 2.2)



def linear_to_gamma22(f: float) -> float:
    return math.pow(f, 1 / 2.2)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument('c_output', type=argparse.FileType('w'))
    parser.add_argument('h_output', type=argparse.FileType('w'))
    opts = parser.parse_args()

    linear_table_srgb: list[int] = []
    srgb_table: list[int] = []

    linear_table_gamma22: list[int] = []

    for i in range(256):
        linear_table_srgb.append(int(srgb_to_linear(float(i) / 255) * 65535 + 0.5))

    for i in range(4096):
        srgb_table.append(int(linear_to_srgb(float(i) / 4095) * 255 + 0.5))

    for i in range(256):
        while True:
            linear = linear_table_srgb[i]
            srgb = srgb_table[linear >> 4]

            if i == srgb:
                break

            linear_table_srgb[i] += 1

    for i in range(256):
        linear_table_gamma22.append(int(gamma22_to_linear(float(i) / 255) * 65535 + 0.5))

    opts.h_output.write("#pragma once\n")
    opts.h_output.write("#include <stdint.h>\n")
    opts.h_output.write("\n")
    opts.h_output.write('/* 8-bit input, 16-bit output, sRGB piece-wise */\n')
    opts.h_output.write("extern const uint16_t srgb_decode_8_to_16_table[256];")

    opts.h_output.write('\n')
    opts.h_output.write('static inline uint16_t\n')
    opts.h_output.write('srgb_decode_8_to_16(uint8_t v)\n')
    opts.h_output.write('{\n')
    opts.h_output.write('    return srgb_decode_8_to_16_table[v];\n')
    opts.h_output.write('}\n')

    opts.h_output.write('\n')
    opts.h_output.write('/* 8-bit input, 8-bit output, sRGB piece-wise */\n')
    opts.h_output.write("extern const uint8_t srgb_decode_8_to_8_table[256];\n")

    opts.h_output.write('\n')
    opts.h_output.write('static inline uint8_t\n')
    opts.h_output.write('srgb_decode_8_to_8(uint8_t v)\n')
    opts.h_output.write('{\n')
    opts.h_output.write('    return srgb_decode_8_to_8_table[v];\n')
    opts.h_output.write('}\n')

    opts.h_output.write('/* 8-bit input, 16-bit output, gamma 2.2 */\n')
    opts.h_output.write("extern const uint16_t gamma22_decode_8_to_16_table[256];")

    opts.h_output.write('\n')
    opts.h_output.write('static inline uint16_t\n')
    opts.h_output.write('gamma22_decode_8_to_16(uint8_t v)\n')
    opts.h_output.write('{\n')
    opts.h_output.write('    return gamma22_decode_8_to_16_table[v];\n')
    opts.h_output.write('}\n')

    opts.h_output.write('\n')
    opts.h_output.write('/* 8-bit input, 8-bit output, gamma 2.2 */\n')
    opts.h_output.write("extern const uint8_t gamma22_decode_8_to_8_table[256];\n")

    opts.h_output.write('\n')
    opts.h_output.write('static inline uint8_t\n')
    opts.h_output.write('gamma22_decode_8_to_8(uint8_t v)\n')
    opts.h_output.write('{\n')
    opts.h_output.write('    return gamma22_decode_8_to_8_table[v];\n')
    opts.h_output.write('}\n')

    opts.c_output.write('#include "srgb.h"\n')
    opts.c_output.write('\n')

    opts.c_output.write("const uint16_t srgb_decode_8_to_16_table[256] = {\n")
    for i in range(256):
        opts.c_output.write(f'    {linear_table_srgb[i]},\n')
    opts.c_output.write('};\n')

    opts.c_output.write("const uint8_t srgb_decode_8_to_8_table[256] = {\n")
    for i in range(256):
        opts.c_output.write(f'    {linear_table_srgb[i] >> 8},\n')
    opts.c_output.write('};\n')

    opts.c_output.write("const uint16_t gamma22_decode_8_to_16_table[256] = {\n")
    for i in range(256):
        opts.c_output.write(f'    {linear_table_gamma22[i]},\n')
    opts.c_output.write('};\n')

    opts.c_output.write("const uint8_t gamma22_decode_8_to_8_table[256] = {\n")
    for i in range(256):
        opts.c_output.write(f'    {linear_table_gamma22[i] >> 8},\n')
    opts.c_output.write('};\n')

if __name__ == '__main__':
    main()
