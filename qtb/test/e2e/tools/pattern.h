/*
 * The test pattern shared by qtb-pattern (paints it in the guest) and
 * qtb-xprobe (verifies it in dom0's X server).
 *
 * A window of any size is divided into PAT_COLS x PAT_ROWS cells of solid
 * colour.  Neighbouring fixed cells always differ, so a shifted, scaled or
 * stale image cannot pass.  Two corner cells carry state: the client advances
 * their colour on every key press and every button press, which makes input
 * that arrived in the guest visible in the picture dom0 shows.
 */
#ifndef QTB_PATTERN_H
#define QTB_PATTERN_H

#include <stdint.h>

#define PAT_COLS 8
#define PAT_ROWS 6
#define PAT_NCOLOURS 8
/* Distance of the four off-centre sample points from the cell edges. */
#define PAT_INSET 3

/* 0xRRGGBB; saturated and pairwise far apart. */
static const uint32_t pat_palette[PAT_NCOLOURS] = {
    0xE6194B, 0x3CB44B, 0xFFE119, 0x4363D8,
    0xF58231, 0x911EB4, 0x42D4F4, 0xF032E6,
};

/* The top-left cell counts key presses, the bottom-right one button presses. */
static inline uint32_t pat_cell_colour(int col, int row, unsigned keys, unsigned buttons)
{
    if (row == 0 && col == 0)
        return pat_palette[keys % PAT_NCOLOURS];
    if (row == PAT_ROWS - 1 && col == PAT_COLS - 1)
        return pat_palette[buttons % PAT_NCOLOURS];
    return pat_palette[(col + 3 * row + 2) % PAT_NCOLOURS];
}

/* Left/top edge of cell index i when `extent` pixels are split into n cells. */
static inline int pat_edge(int i, int n, int extent)
{
    return (int)((long)i * extent / n);
}

#endif
