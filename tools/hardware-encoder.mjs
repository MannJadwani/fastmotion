// Keep the frame pool output and the project renderer on the same matrix,
// transfer function, range and codec. The input contains full-range BGRA.
export const hardwareFilter =
  'copy,zscale=matrix=709:range=limited:primariesin=709:primaries=709:transferin=709:transfer=709';

export function hardwareEncoder(bps) {
  return [
    'h264_videotoolbox',
    '-colorspace:v',
    'bt709',
    '-color_primaries:v',
    'bt709',
    '-color_trc:v',
    'bt709',
    '-color_range',
    'tv',
    '-b:v',
    String(bps),
  ];
}
