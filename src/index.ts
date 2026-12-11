import fs from 'fs';
import path from 'path';
import os from 'os';
import { execSync } from 'child_process';
import ffmpeg from './ffmpeg.js';
import { ResizeOptions, Dimension } from './types.js';

export const CONFIG_PATH = path.join(os.homedir(), '.auto_resize_config.json');

export interface ConfigDimension {
  w: number;
  h: number;
}

export interface BlurConfig {
  type: 'gaussian' | 'box' | 'smart';
  params: Record<string, any>;
}

interface GlobalConfig {
  dimensions?: ConfigDimension[];
  demensions?: ConfigDimension[];
  replacer?: string;
  blur?: BlurConfig;
  exposure?: number;
}

export interface LoadedConfig {
  dimensions: ConfigDimension[];
  replacer: string;
  blur: BlurConfig;
  exposure: number;
}

/**
 * Calculates a simplified ratio label from width and height (e.g. 1080x1080 -> 1x1, 1920x1080 -> 16x9)
 */
export function getFractionLabel(w: number, h: number): string {
  const gcd = (a: number, b: number): number => b === 0 ? a : gcd(b, a % b);
  const divisor = gcd(w, h);
  return `${w / divisor}x${h / divisor}`;
}

/**
 * Escapes RegExp metacharacters in a user-provided literal string.
 */
export function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * Resolves and canonicalizes a file path for reliable equality checks (case-insensitive on Windows).
 */
export function normalizePathForCompare(filePath: string): string {
  let candidate = path.resolve(filePath);
  try {
    candidate = fs.realpathSync.native(candidate);
  } catch {
    const segments: string[] = [];
    let current = candidate;
    while (true) {
      const parent = path.dirname(current);
      if (parent === current) {
        break;
      }
      segments.unshift(path.basename(current));
      current = parent;
      try {
        const realAncestor = fs.realpathSync.native(current);
        candidate = path.join(realAncestor, ...segments);
        break;
      } catch {
        // Keep walking up until an existing ancestor is found
      }
    }
  }
  const normalized = candidate.replace(/\\/g, '/');
  return process.platform === 'win32' ? normalized.toLowerCase() : normalized;
}

/**
 * Checks whether two paths refer to the same file on disk.
 */
export function isSameFilePath(pathA: string, pathB: string): boolean {
  return normalizePathForCompare(pathA) === normalizePathForCompare(pathB);
}

export interface BuildOutputPathParams {
  inputPath: string;
  targetDir: string;
  width: number;
  height: number;
  replacer: string;
  shouldRename: boolean;
  isDuplicatedFraction: boolean;
  currentDate?: string;
  gameName?: string;
  owner?: string;
  reservedPaths?: Set<string>;
}

export interface TargetDimensionSpec {
  width: number;
  height: number;
}

export interface BatchResolutionSuffixParams {
  inputPath: string;
  targetDir: string;
  targets: TargetDimensionSpec[];
  configDimensions: ConfigDimension[];
  replacer: string;
  shouldRename: boolean;
  currentDate?: string;
  gameName?: string;
  owner?: string;
  preReservedPaths?: Set<string>;
}

interface ComputedStem {
  stem: string;
  hasResSuffix: boolean;
}

function computeOutputStem(params: {
  base: string;
  width: number;
  height: number;
  replacer: string;
  shouldRename: boolean;
  isDuplicatedFraction: boolean;
  currentDate: string;
  gameName: string;
  owner: string;
}): ComputedStem {
  const {
    base,
    width,
    height,
    replacer,
    shouldRename,
    isDuplicatedFraction,
    currentDate,
    gameName,
    owner
  } = params;

  const frac = getFractionLabel(width, height);
  const resSuffix = `${width}x${height}`;
  const trimmedReplacer = (replacer || '').trim();

  if (shouldRename) {
    const sameAsReplacer =
      trimmedReplacer.length > 0 &&
      frac.toLowerCase() === trimmedReplacer.toLowerCase();
    const renamedBase = `${currentDate}_${gameName}_${owner}_${frac}_${base}`;
    if (isDuplicatedFraction || sameAsReplacer) {
      if (renamedBase.toLowerCase().endsWith(`_${resSuffix.toLowerCase()}`)) {
        return { stem: renamedBase, hasResSuffix: true };
      }
      return {
        stem: `${renamedBase}_${resSuffix}`,
        hasResSuffix: true
      };
    }
    return {
      stem: renamedBase,
      hasResSuffix: false
    };
  }

  const regex =
    trimmedReplacer.length > 0
      ? new RegExp(escapeRegExp(trimmedReplacer), 'gi')
      : null;

  if (regex && base.search(regex) !== -1) {
    const tempName = base.replace(regex, () => frac);
    if (isDuplicatedFraction) {
      if (tempName.toLowerCase().endsWith(`_${resSuffix.toLowerCase()}`)) {
        return { stem: tempName, hasResSuffix: true };
      }
      return { stem: `${tempName}_${resSuffix}`, hasResSuffix: true };
    }
    return { stem: tempName, hasResSuffix: false };
  }

  if (isDuplicatedFraction) {
    const stemWithFrac = `${base}_${frac}`;
    if (stemWithFrac.toLowerCase().endsWith(`_${resSuffix.toLowerCase()}`)) {
      return { stem: stemWithFrac, hasResSuffix: true };
    }
    return { stem: `${stemWithFrac}_${resSuffix}`, hasResSuffix: true };
  }
  return { stem: `${base}_${frac}`, hasResSuffix: false };
}

/**
 * Determines whether all targets in a file's batch should include the `_WxH` resolution suffix.
 * Returns true if any target ratio has multiple distinct sizes across config + targets,
 * or if any target without `_WxH` would collide with the input, a reserved path, or another target.
 */
export function shouldBatchUseResolutionSuffix(
  params: BatchResolutionSuffixParams
): boolean {
  const {
    inputPath,
    targetDir,
    targets,
    configDimensions,
    replacer,
    shouldRename,
    currentDate = '',
    gameName = '',
    owner = '',
    preReservedPaths
  } = params;

  if (targets.length === 0) {
    return false;
  }

  const distinctSizes = new Map<string, { w: number; h: number }>();
  const targetFractions = new Set<string>(
    targets.map(t => getFractionLabel(t.width, t.height))
  );
  for (const dim of configDimensions) {
    if (dim.w <= 100 && dim.h <= 100 && targetFractions.has(getFractionLabel(dim.w, dim.h))) {
      continue;
    }
    distinctSizes.set(`${dim.w}x${dim.h}`, { w: dim.w, h: dim.h });
  }
  for (const t of targets) {
    distinctSizes.set(`${t.width}x${t.height}`, { w: t.width, h: t.height });
  }

  const mergedFractionCounts: Record<string, number> = {};
  for (const dim of distinctSizes.values()) {
    const frac = getFractionLabel(dim.w, dim.h);
    mergedFractionCounts[frac] = (mergedFractionCounts[frac] || 0) + 1;
  }

  for (const t of targets) {
    const frac = getFractionLabel(t.width, t.height);
    if ((mergedFractionCounts[frac] || 0) > 1) {
      return true;
    }
  }

  const ext = path.extname(inputPath);
  const base = path.basename(inputPath, ext);
  const seenCandidates = new Set<string>();

  for (const t of targets) {
    const { stem, hasResSuffix } = computeOutputStem({
      base,
      width: t.width,
      height: t.height,
      replacer,
      shouldRename,
      isDuplicatedFraction: false,
      currentDate,
      gameName,
      owner
    });
    if (hasResSuffix) {
      return true;
    }

    const candidatePath = path.join(targetDir, `${stem}${ext}`).replace(/\\/g, '/');
    const normalized = normalizePathForCompare(candidatePath);
    if (
      isSameFilePath(candidatePath, inputPath) ||
      preReservedPaths?.has(normalized) ||
      seenCandidates.has(normalized)
    ) {
      return true;
    }
    seenCandidates.add(normalized);
  }

  return false;
}

/**
 * Builds a collision-free output path so FFmpeg never writes to the input file or clobbers batch outputs.
 */
export function buildSafeOutputPath(params: BuildOutputPathParams): string {
  const {
    inputPath,
    targetDir,
    width,
    height,
    replacer,
    shouldRename,
    isDuplicatedFraction,
    currentDate = '',
    gameName = '',
    owner = '',
    reservedPaths
  } = params;

  const ext = path.extname(inputPath);
  const base = path.basename(inputPath, ext);
  const resSuffix = `${width}x${height}`;

  let { stem, hasResSuffix } = computeOutputStem({
    base,
    width,
    height,
    replacer,
    shouldRename,
    isDuplicatedFraction,
    currentDate,
    gameName,
    owner
  });

  const toCandidatePath = (candidateStem: string): string =>
    path.join(targetDir, `${candidateStem}${ext}`).replace(/\\/g, '/');

  const hasCollision = (candidatePath: string): boolean => {
    if (isSameFilePath(candidatePath, inputPath)) {
      return true;
    }
    if (reservedPaths && reservedPaths.has(normalizePathForCompare(candidatePath))) {
      return true;
    }
    return false;
  };

  let candidatePath = toCandidatePath(stem);

  if (
    hasCollision(candidatePath) &&
    !hasResSuffix &&
    !stem.toLowerCase().endsWith(`_${resSuffix.toLowerCase()}`)
  ) {
    stem = `${stem}_${resSuffix}`;
    candidatePath = toCandidatePath(stem);
  }

  if (hasCollision(candidatePath)) {
    const resizedBase = stem.toLowerCase().endsWith('_resized')
      ? stem
      : `${stem}_resized`;
    let finalStem = resizedBase;
    let counter = 2;
    candidatePath = toCandidatePath(finalStem);
    while (hasCollision(candidatePath)) {
      finalStem = `${resizedBase}_${counter}`;
      candidatePath = toCandidatePath(finalStem);
      counter++;
    }
  }

  if (reservedPaths) {
    reservedPaths.add(normalizePathForCompare(candidatePath));
  }

  return candidatePath;
}

/**
 * Loads the global configurations from ~/.auto_resize_config.json
 */
export function loadGlobalConfig(): LoadedConfig {
  const defaultDimensions = [
    { w: 1080, h: 1080 },
    { w: 1920, h: 1080 }
  ];
  const defaultReplacer = '9x16';
  const defaultBlur: BlurConfig = {
    type: 'gaussian',
    params: {
      sigma: 20,
      steps: 3
    }
  };
  const defaultExposure = 0.0;

  if (!fs.existsSync(CONFIG_PATH)) {
    const defaultConfig = {
      dimensions: defaultDimensions,
      replacer: defaultReplacer,
      blur: defaultBlur,
      exposure: defaultExposure
    };
    try {
      fs.writeFileSync(CONFIG_PATH, JSON.stringify(defaultConfig, null, 2), 'utf-8');
    } catch (err: any) {}
    return { dimensions: defaultDimensions, replacer: defaultReplacer, blur: defaultBlur, exposure: defaultExposure };
  }

  try {
    const content = fs.readFileSync(CONFIG_PATH, 'utf-8');
    const parsed = JSON.parse(content) as GlobalConfig;
    const list = parsed.dimensions || parsed.demensions || defaultDimensions;
    const replacer = parsed.replacer || defaultReplacer;
    const blur = parsed.blur || defaultBlur;
    const exposure = typeof parsed.exposure === 'number' ? parsed.exposure : defaultExposure;

    // Migrate legacy fractional ratios to absolute pixel sizes automatically
    let migrated = false;
    const updatedList = list.map(dim => {
      if (dim.w === 1 && dim.h === 1) { migrated = true; return { w: 1080, h: 1080 }; }
      if (dim.w === 16 && dim.h === 9) { migrated = true; return { w: 1920, h: 1080 }; }
      if (dim.w === 9 && dim.h === 16) { migrated = true; return { w: 1080, h: 1920 }; }
      return dim;
    });

    if (migrated || !parsed.replacer || !parsed.blur || parsed.exposure === undefined) {
      try {
        fs.writeFileSync(
          CONFIG_PATH,
          JSON.stringify({ dimensions: updatedList, replacer, blur, exposure }, null, 2),
          'utf-8'
        );
      } catch (e) {}
    }

    return { dimensions: updatedList, replacer, blur, exposure };
  } catch (err: any) {
    return { dimensions: defaultDimensions, replacer: defaultReplacer, blur: defaultBlur, exposure: defaultExposure };
  }
}

interface VideoMetadata {
  width: number;
  height: number;
}

/**
 * Probes the video file to retrieve its display dimensions, taking rotation metadata into account.
 */
export function getVideoMetadata(inputPath: string): Promise<VideoMetadata> {
  const normalizedPath = inputPath.replace(/\\/g, '/');
  return new Promise((resolve, reject) => {
    ffmpeg.ffprobe(normalizedPath, (err, metadata) => {
      if (err) {
        return reject(new Error(`Failed to probe video: ${err.message}`));
      }
      const stream = metadata.streams.find(s => s.codec_type === 'video');
      if (!stream || stream.width === undefined || stream.height === undefined) {
        return reject(new Error('No valid video stream found in file'));
      }

      let width = stream.width;
      let height = stream.height;

      // Handle video rotation metadata (e.g. from phones)
      const rotationTag = stream.tags?.rotate;
      const sideDataRotation = stream.side_data_list?.find((d: any) => d.rotation !== undefined)?.rotation;
      const rotation = Math.abs(parseInt(rotationTag || String(sideDataRotation || 0), 10));

      if (rotation === 90 || rotation === 270) {
        width = stream.height;
        height = stream.width;
      }

      resolve({ width, height });
    });
  });
}

/**
 * Calculates target dimensions based on options and original video metadata.
 */
export function calculateTargetDimensions(options: ResizeOptions, original: VideoMetadata): Dimension {
  let targetW = 1080;
  let targetH = 1080;

  const { aspectRatio, width, height } = options;

  if (aspectRatio === 'custom') {
    if (!width || !height) {
      throw new Error('Custom aspect ratio requires width and height');
    }
    return { width: Math.round(width / 2) * 2, height: Math.round(height / 2) * 2 };
  }

  const srcW = original.width;
  const srcH = original.height;
  const baseDimension = srcH > 0 ? srcH : 1080;

  if (aspectRatio === '1:1') {
    targetW = baseDimension;
    targetH = baseDimension;
  } else if (aspectRatio === '9:16') {
    targetH = baseDimension;
    targetW = Math.round((baseDimension * 9) / 16);
  } else if (aspectRatio === '16:9') {
    targetH = baseDimension;
    targetW = Math.round((baseDimension * 16) / 9);
  }

  targetW = Math.round(targetW / 2) * 2;
  targetH = Math.round(targetH / 2) * 2;

  return { width: targetW, height: targetH };
}

/**
 * Resize a video using a blurred background.
 */
export async function resizeVideo(
  options: ResizeOptions,
  onProgress?: (percent: number) => void
): Promise<void> {
  const inputPath = options.inputPath.replace(/\\/g, '/');
  const outputPath = options.outputPath.replace(/\\/g, '/');
  if (isSameFilePath(inputPath, outputPath)) {
    throw new Error(
      `Output path cannot be the same as input file (FFmpeg cannot edit in-place): ${outputPath}`
    );
  }
  const metadata = await getVideoMetadata(inputPath);
  const target = calculateTargetDimensions({ ...options, inputPath, outputPath }, metadata);

  const targetW = target.width;
  const targetH = target.height;

  // Load blur configuration
  const { blur } = loadGlobalConfig();
  
  // 1. Resolve target blur type
  let targetBlurType: 'gaussian' | 'box' | 'smart' = 'gaussian';
  if (options.blurOverrideType) {
    targetBlurType = options.blurOverrideType;
  } else if (blur && blur.type) {
    targetBlurType = blur.type;
  }

  // 2. Resolve blur parameters
  let blurFilter = 'gblur';
  let blurOpts: any = { sigma: 20, steps: 3 };

  if (targetBlurType === 'gaussian') {
    blurFilter = 'gblur';
    let sigma = 20;
    let steps = 3;

    if (options.blurOverrideParams && options.blurOverrideParams.length > 0) {
      sigma = isNaN(options.blurOverrideParams[0]) ? 20 : options.blurOverrideParams[0];
      steps = isNaN(options.blurOverrideParams[1]) ? 3 : options.blurOverrideParams[1];
    } else if (blur && blur.type === 'gaussian' && blur.params) {
      sigma = typeof blur.params.sigma === 'number' ? blur.params.sigma : 20;
      steps = typeof blur.params.steps === 'number' ? blur.params.steps : 3;
    }
    blurOpts = { sigma, steps };
  } else if (targetBlurType === 'box') {
    blurFilter = 'boxblur';
    let radius = 20;
    let power = 2;

    if (options.blurOverrideParams && options.blurOverrideParams.length > 0) {
      radius = isNaN(options.blurOverrideParams[0]) ? 20 : options.blurOverrideParams[0];
      power = isNaN(options.blurOverrideParams[1]) ? 2 : options.blurOverrideParams[1];
    } else if (blur && blur.type === 'box' && blur.params) {
      radius = typeof blur.params.radius === 'number' ? blur.params.radius : 20;
      power = typeof blur.params.power === 'number' ? blur.params.power : 2;
    }
    blurOpts = { lr: radius, lp: power };
  } else if (targetBlurType === 'smart') {
    blurFilter = 'smartblur';
    let radius = 5;
    let strength = 1.0;
    let threshold = -0.5;

    if (options.blurOverrideParams && options.blurOverrideParams.length > 0) {
      radius = isNaN(options.blurOverrideParams[0]) ? 5 : options.blurOverrideParams[0];
      strength = isNaN(options.blurOverrideParams[1]) ? 1.0 : options.blurOverrideParams[1];
      threshold = isNaN(options.blurOverrideParams[2]) ? -0.5 : options.blurOverrideParams[2];
    } else if (blur && blur.type === 'smart' && blur.params) {
      radius = typeof blur.params.radius === 'number' ? blur.params.radius : 5;
      strength = typeof blur.params.strength === 'number' ? blur.params.strength : 1.0;
      threshold = typeof blur.params.threshold === 'number' ? blur.params.threshold : -0.5;
    }
    blurOpts = { lr: radius, ls: strength, lt: threshold };
  }

  // Load exposure configuration
  const config = loadGlobalConfig();
  const targetExposure = options.blurOverrideExposure !== undefined 
    ? options.blurOverrideExposure 
    : (config.exposure !== undefined ? config.exposure : 0.0);

  // Performance Optimization:
  // Downscale background to max 480px dimension to calculate blur and exposure on ~80% fewer pixels.
  // Then upscale back to target dimensions with fast_bilinear. Visually identical for heavy blur.
  const maxBgDim = 480;
  const scaleRatio = Math.min(1, maxBgDim / Math.max(targetW, targetH));
  const bgW = Math.round((targetW * scaleRatio) / 2) * 2;
  const bgH = Math.round((targetH * scaleRatio) / 2) * 2;

  // Scale blur parameters proportionally to the downscaled resolution
  const scaledBlurOpts: any = { ...blurOpts };
  if (blurFilter === 'gblur' && typeof blurOpts.sigma === 'number') {
    scaledBlurOpts.sigma = Math.max(1, Math.round(blurOpts.sigma * scaleRatio));
    scaledBlurOpts.steps = Math.min(2, blurOpts.steps || 3);
  } else if (blurFilter === 'boxblur' && typeof blurOpts.lr === 'number') {
    scaledBlurOpts.lr = Math.max(1, Math.round(blurOpts.lr * scaleRatio));
  } else if (blurFilter === 'smartblur' && typeof blurOpts.lr === 'number') {
    scaledBlurOpts.lr = Math.max(1, Math.round(blurOpts.lr * scaleRatio));
  }

  // Build the filter description array for fluent-ffmpeg complexFilter:
  // 1. bg_scale: scale input video down to ~480p resolution
  // 2. bg_crop: crop the scaled background to fit the target aspect ratio
  // 3. bg_blur: apply blur at 480p (runs ~5x faster than 1080p/4K)
  // 4. bg_dark (optional): adjust exposure EV of background at 480p
  // 5. bg_upscale: upscale blurred background back to target resolution for canvas
  // 6. fg_scale: scale original input video to fit inside target box, keeping original aspect ratio
  // 7. overlay: overlay fg centered on top of background
  const filters: any[] = [
    {
      filter: 'scale',
      options: {
        w: bgW,
        h: bgH,
        force_original_aspect_ratio: 'increase'
      },
      inputs: '0:v',
      outputs: 'bg_scale'
    },
    {
      filter: 'crop',
      options: {
        w: bgW,
        h: bgH
      },
      inputs: 'bg_scale',
      outputs: 'bg_crop'
    },
    {
      filter: blurFilter,
      options: scaledBlurOpts,
      inputs: 'bg_crop',
      outputs: 'bg_blur'
    }
  ];

  let bgOutput = 'bg_blur';

  if (targetExposure !== 0) {
    filters.push({
      filter: 'exposure',
      options: {
        exposure: targetExposure
      },
      inputs: 'bg_blur',
      outputs: 'bg_dark'
    });
    bgOutput = 'bg_dark';
  }

  // Upscale background to target resolution if downscaled
  if (bgW < targetW || bgH < targetH) {
    filters.push({
      filter: 'scale',
      options: {
        w: targetW,
        h: targetH,
        flags: 'fast_bilinear'
      },
      inputs: bgOutput,
      outputs: 'bg_upscaled'
    });
    bgOutput = 'bg_upscaled';
  }

  filters.push(
    {
      filter: 'scale',
      options: {
        w: targetW,
        h: targetH,
        force_original_aspect_ratio: 'decrease'
      },
      inputs: '0:v',
      outputs: 'fg_scale'
    },
    {
      filter: 'overlay',
      options: {
        x: '(W-w)/2',
        y: '(H-h)/2'
      },
      inputs: [bgOutput, 'fg_scale'],
      outputs: 'outv'
    }
  );

  return new Promise<void>((resolve, reject) => {
    const runFfmpeg = (encoder: string) => {
      const isCpu = encoder === 'libx264';
      const outputOpts = [
        '-map [outv]',       // map the video from filter output
        '-map 0:a?',         // map audio if it exists in input (optional)
        '-c:a aac',          // encode audio using AAC
        `-c:v ${encoder}`,   // encode video using selected HW/SW encoder
        '-pix_fmt yuv420p'   // maximum compatibility pixel format
      ];

      // Add preset parameter depending on encoder compatibility
      if (isCpu) {
        outputOpts.push('-preset medium');
      } else if (encoder === 'h264_nvenc') {
        outputOpts.push('-preset p4'); // NVENC specific preset
      } else {
        outputOpts.push('-preset medium');
      }

      const cmd = ffmpeg(inputPath);
      // Enable hardware decoding if using hardware acceleration
      if (!isCpu) {
        cmd.inputOptions(['-hwaccel auto']);
      }

      cmd
        .complexFilter(filters)
        .outputOptions(outputOpts)
        .output(outputPath)
        .on('progress', (progress) => {
          if (onProgress && progress.percent !== undefined) {
            onProgress(Math.max(0, Math.min(100, progress.percent)));
          }
        })
        .on('end', () => {
          resolve();
        })
        .on('error', (err) => {
          // If hardware encoding fails, automatically fallback to CPU
          if (!isCpu) {
            console.warn(`\n[Cảnh báo] Render phần cứng bằng ${encoder} thất bại. Đang tự động chuyển sang CPU (libx264)...`);
            runFfmpeg('libx264');
          } else {
            reject(new Error(`FFmpeg error: ${err.message}`));
          }
        })
        .run();
    };

    const initialEncoder = getHardwareEncoder();
    if (initialEncoder !== 'libx264') {
      console.log(`  [GPU] Phát hiện GPU tương thích. Sử dụng bộ mã hóa phần cứng: ${initialEncoder}`);
    }
    runFfmpeg(initialEncoder);
  });
}

let cachedEncoder: string | null = null;

/**
 * Detects matching Windows GPU video controllers to retrieve available H264 hardware encoders
 */
export function getHardwareEncoder(): string {
  if (cachedEncoder !== null) {
    return cachedEncoder;
  }

  // Default fallback is CPU software encoder
  cachedEncoder = 'libx264';

  try {
    const output = execSync('wmic path win32_VideoController get name', { stdio: ['pipe', 'pipe', 'ignore'] }).toString().toLowerCase();
    if (output.includes('nvidia')) {
      cachedEncoder = 'h264_nvenc';
    } else if (output.includes('amd') || output.includes('radeon')) {
      cachedEncoder = 'h264_amf';
    } else if (output.includes('intel')) {
      cachedEncoder = 'h264_qsv';
    }
  } catch (e) {
    try {
      const outputPs = execSync('powershell -NoProfile -Command "Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name"', { stdio: ['pipe', 'pipe', 'ignore'] }).toString().toLowerCase();
      if (outputPs.includes('nvidia')) {
        cachedEncoder = 'h264_nvenc';
      } else if (outputPs.includes('amd') || outputPs.includes('radeon')) {
        cachedEncoder = 'h264_amf';
      } else if (outputPs.includes('intel')) {
        cachedEncoder = 'h264_qsv';
      }
    } catch (pe) {}
  }

  return cachedEncoder;
}
