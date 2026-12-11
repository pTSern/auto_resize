#!/usr/bin/env node

import { spawn } from 'child_process';

console.log('====================================================');
console.log('       AUTO RESIZE VIDEO - INSTALLER LAUNCHER (rsi)');
console.log('====================================================');

const psScript = [
  '[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12',
  '$p = Join-Path $env:TEMP "install_auto_resize.ps1"',
  '$u = "https://raw.githubusercontent.com/pTSern/auto_resize/master/install.ps1?ts=" + [DateTime]::UtcNow.Ticks',
  'Invoke-WebRequest -Uri $u -Headers @{ "Cache-Control" = "no-cache" } -OutFile $p -UseBasicParsing',
  '& $p'
].join('; ');

// Spawn PowerShell to download and execute the latest online installer script interactively
const child = spawn('powershell', [
  '-NoProfile',
  '-ExecutionPolicy',
  'Bypass',
  '-Command',
  psScript
], {
  stdio: 'inherit'
});

child.on('exit', (code) => {
  process.exit(code || 0);
});
