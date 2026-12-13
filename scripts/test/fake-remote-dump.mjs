#!/usr/bin/env node
// Test fixture standing in for scripts/dump-apple-music-library.mjs on the Air: writes a tiny XML.
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
const i = process.argv.indexOf('--out-dir');
const dir = i >= 0 ? process.argv[i + 1] : '.';
mkdirSync(dir, { recursive: true });
writeFileSync(join(dir, 'apple-music-library.xml'), '<?xml version="1.0"?><plist version="1.0"><dict/></plist>\n');
console.log('fake library export ok');
