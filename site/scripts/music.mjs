/** Eighth notes in 4/4. The recordings are rendered by aya-score, never by this module. */
export const choices = [12, 13, 16];
export const bpm = 150;
export const bar = 8;
export const eighthSeconds = 30 / bpm;
export const firstVoice = 13 * bar * eighthSeconds;

// Slots are numbered 0..7 clockwise, starting on beat one.
export function circuit(period) {
  const slots = [0];
  for (let next = period % bar; next; next = (next + period) % bar) slots.push(next);
  return slots;
}

// A controlled listening comparison. Only the period of "strike" changes.
// The quiet kit marks all eight positions, with a bass accent on the downbeat.
export function study(period) {
  if (!choices.includes(period)) throw new RangeError('No recording for this period');
  const bars = 14;
  return {
    version: 1, id: 'chime-study', title: 'Three Notes / Rhythm Study',
    tempo: bpm, beatsPerBar: 4, bars, masterGain: 0.74,
    tracks: [
      {id:'chime', name:'Chime', instrument:'bell', gain:0.79, pan:0.05,
       patch:{attack:0.002, release:0.48, cutoff:10500, delaySend:0}},
      {id:'foot', name:'Downbeat', instrument:'kick', gain:0.5, pan:0},
      {id:'tock', name:'Pulse', instrument:'hat', gain:0.24, pan:-0.1},
      {id:'floor', name:'D', instrument:'bass', gain:0.4, pan:0,
       patch:{attack:0.01, release:0.19, cutoff:810, delaySend:0}}
    ],
    patterns: [
      {id:'strike', length:period/2, notes:[[0,0.23,66,0.97],[0.75,0.18,73,0.8],[1.5,0.62,74,0.86]]},
      {id:'kick', length:4, notes:[[0,0.19,36,0.95],[1,0.11,36,0.42],[2,0.11,36,0.55],[3,0.11,36,0.42]]},
      {id:'tick', length:4, notes:Array.from({length:8}, (_, i) => [i/2,0.09,72,i%2?0.49:0.63])},
      {id:'anchor', length:4, notes:[[0,0.78,38,0.94]]}
    ],
    clips: [['chime','strike'],['foot','kick'],['tock','tick'],['floor','anchor']].map(
      ([track, pattern]) => ({track,pattern,at:0,length:bars*4}))
  };
}
