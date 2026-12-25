export function segments(v: number[], lengths: number[]) {
  let x = 0,
    y = 0;
  return lengths.map((l, i) => {
    const dx = l * Math.sin(v[i]),
      dy = -l * Math.cos(v[i]);
    x += dx;
    y += dy;
    return { x: x - dx / 2, y: y - dy / 2, angle: v[i], length: l };
  });
}
export function thrust(angle: number) {
  return [-Math.sin(angle), Math.cos(angle)];
}
