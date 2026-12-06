// Build step for the image-build workload: writes and hashes 3000 files inside the image layer.
import { createHash } from 'node:crypto';
import fs from 'node:fs';

fs.mkdirSync('out', { recursive: true });
const h = createHash('sha256');
for (let i = 0; i < 3000; i++) {
  const text = `${i}:`.repeat(200);
  fs.writeFileSync(`out/${i}.txt`, text);
  h.update(text);
}
fs.writeFileSync('out/digest.txt', h.digest('hex'));
