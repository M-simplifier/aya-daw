import { circuit } from './music.mjs';

const radian = Math.PI / 4;
const point = (slot, radius) => [Math.sin(slot*radian) * radius, -Math.cos(slot*radian) * radius]
  .map(value => +value.toFixed(2));
const xy = ([x,y]) => `x="${x}" y="${y}"`;
const centre = ([x,y]) => `cx="${x}" cy="${y}"`;
const series = (n, draw) => Array.from({length:n}, (_,i) => draw(i)).join('');

// A guilloché built from the opening of AURORA. Each ribbon connects one
// entrance to the next one, five eighth notes further round the dial.
export function star() {
  const petals = series(36, i => {
    const f = i / 35;
    const path = `M0,-214 C${point(1.45 - 1.35*f, (1-f)*356 + 100)} ${point(4.63 - f*.42, 38+f*364)} ${point(5,214)}`;
    return `<path d="${path}"/>`;
  });
  const petalsAt = series(8, i => `<use href="#silk" transform="rotate(${i*45})" stroke="url(#strand-${i%4})"/>`);
  const palette = [['#cdfbc0','#7ffddd','#47a3ff'],['#bafaff','#5e96ff','#8484ff'],
    ['#9ad5ff','#ad95ff','#ffbcdd'],['#a19bff','#e4b4fa','#a6ffe1']];
  const gradients = palette.map(([a,b,c],i) => `<linearGradient id="strand-${i}" x1="0%" y1="0%" x2="65%" y2="100%">
        <stop stop-color="${a}"/><stop offset=".48" stop-color="${b}"/><stop offset="1" stop-color="${c}"/>
      </linearGradient>`).join('');
  const ticks = series(128,i=>`<path d="M${point(i/16,249)} L${point(i/16,i%16===0?260:i%4===0?256:252)}"/>`);
  const slots = circuit(13);
  const markers = series(8, i => `<g data-slot="${i}" class="position${i===0?' active':''}">
      <circle ${centre(point(i,214))} r="12" class="halo"/>
      <circle ${centre(point(i,214))} r="5.5" class="gem"/>
      <text ${xy(point(i,278))} class="beat" dy=".34em">${i%2?'&amp;':i/2+1}</text>
    </g>`);
  const links = slots.map((slot,i)=>`<path data-chord="${slot}" d="M${point(slot,214)} L${point(slots[(i+1)%slots.length],214)}"/>`).join('');
  return `<svg class="star" viewBox="-300 -300 600 600" aria-hidden="true">
    <defs>
      ${gradients}
      <g id="silk" stroke-width=".85" stroke-opacity=".64" fill="none">${petals}</g>
    </defs>
    <g class="dial" stroke="currentColor" fill="none">
      <circle r="244" stroke-opacity=".32"/><circle r="214" stroke-opacity=".18"/>${ticks}
    </g>
    ${petalsAt}
    <g class="chords">${links}</g>
    <g class="positions">${markers}</g>
  </svg>`;
}

export function grid(period) {
  // Show every entrance in the fourteen-bar study, including the downbeat
  // one cycle later. Vertical distance is proportional to elapsed time.
  const slots = Array.from({ length:Math.ceil(14*8/period) }, (_,i)=>i*period%8);
  const yAt = row => +(row*period*155/(14*8)+34).toFixed(2);
  const cell = (n, row) => {
    const x = n*48 + 24, y = yAt(row);
    return `<circle cx="${x}" cy="${y}" r="${slots[row]===n?6:1.75}" class="${slots[row]===n?'hit':'rest'}"/>`;
  };
  const rows = slots.map((slot,i)=>`<g data-row="${i}">${series(8,n=>cell(n,i))}</g>`).join('');
  const heading = series(8,i=>`<text x="${i*48+24}" y="15">${i%2?'&amp;':i/2+1}</text>`);
  const coordinates = slots.map((slot,row) => `${slot*48+24},${yAt(row)}`).join(' ');
  return `<svg class="grid" viewBox="0 0 384 198" aria-hidden="true">
    ${series(4,i=>`<rect x="${i*96}" y="0" width="48" height="198"/>`)}
    ${heading}
    <polyline points="${coordinates}" fill="none"/>
    ${rows}
  </svg>`;
}
