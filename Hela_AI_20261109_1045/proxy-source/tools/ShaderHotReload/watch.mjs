import { createHash, randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

function requiredPath(name) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return path.resolve(value);
}

const dumpDir = requiredPath("HELA_DUMP_DIR");
const overridesDir = requiredPath("HELA_OVERRIDES_DIR");
const stagingRoot = requiredPath("HELA_STAGING_ROOT");
const shaderLabModule = requiredPath("HELA_SHADERLAB_MODULE");
const shaderLabDist = path.dirname(shaderLabModule);
const logPath = process.env.HELA_PROXY_LOG ? path.resolve(process.env.HELA_PROXY_LOG) : undefined;
const bindingMapPath = process.env.HELA_BINDING_MAP
  ? path.resolve(process.env.HELA_BINDING_MAP)
  : undefined;

const [{ buildHelaOverrideStage }, { parseHelaProxyLogFile }, { fnv1a64 }] = await Promise.all([
  import(pathToFileURL(shaderLabModule).href),
  import(pathToFileURL(path.join(shaderLabDist, "hela-log-parser.js")).href),
  import(pathToFileURL(path.join(shaderLabDist, "dxil-precompile.js")).href),
]);

const stableWaitMs = 100;
const maxStableChecks = 200;
const queued = [];
const queuedHashes = new Set();
const retryableHashes = new Set();
let active = false;
let stageSequence = 0;
let cachedLogState = "";
let cachedLogReport;
let logDebounce;

function writeLog(message) {
  console.log(`[Hela-ShaderForge] ${message}`);
}

function isShaderFile(name) {
  return /^[0-9a-f]{16}\.dxil$/.test(name);
}

function containsPath(parent, candidate) {
  const relative = path.relative(parent, candidate);
  return relative === "" || (!relative.startsWith(`..${path.sep}`) &&
    relative !== ".." && !path.isAbsolute(relative));
}

function enqueue(hash, reason) {
  const normalized = hash.toLowerCase();
  if (queuedHashes.has(normalized)) return;
  queuedHashes.add(normalized);
  queued.push({ hash: normalized, reason });
  void drainQueue();
}

async function waitForStableFile(filePath) {
  let previous = "";
  let stableChecks = 0;
  for (let i = 0; i < maxStableChecks; i++) {
    let stat;
    try {
      stat = await fs.promises.lstat(filePath);
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
      await new Promise((resolve) => setTimeout(resolve, stableWaitMs));
      continue;
    }
    if (!stat.isFile() || stat.isSymbolicLink()) {
      throw new Error(`DXIL dump is not a regular file: ${filePath}`);
    }
    if (stat.size === 0) {
      await new Promise((resolve) => setTimeout(resolve, stableWaitMs));
      continue;
    }
    const current = `${stat.size}:${stat.mtimeMs}`;
    if (current === previous) {
      stableChecks++;
      if (stableChecks >= 2) return;
    } else {
      previous = current;
      stableChecks = 0;
    }
    await new Promise((resolve) => setTimeout(resolve, stableWaitMs));
  }
  throw new Error(`DXIL dump did not stabilize: ${filePath}`);
}

async function getLogReport() {
  if (!logPath) return undefined;
  let stat;
  try {
    stat = await fs.promises.stat(logPath);
  } catch (error) {
    if (error?.code === "ENOENT") return undefined;
    throw error;
  }
  const state = `${stat.size}:${stat.mtimeMs}`;
  if (state !== cachedLogState) {
    cachedLogState = state;
    try {
      cachedLogReport = parseHelaProxyLogFile(logPath);
    } catch (error) {
      cachedLogReport = undefined;
      writeLog(`JIT_LOG_UNAVAILABLE reason=${String(error?.message ?? error)}`);
    }
  }
  return cachedLogReport;
}

async function atomicPromote(sourcePath, destinationPath, expectedSha256) {
  await fs.promises.mkdir(path.dirname(destinationPath), { recursive: true });
  let existing;
  try {
    existing = await fs.promises.readFile(destinationPath);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
  }
  if (existing) {
    const existingSha = createHash("sha256").update(existing).digest("hex");
    if (existingSha === expectedSha256.toLowerCase()) return "already-present";
    throw new Error(`refusing to replace different override: ${destinationPath}`);
  }

  const temporaryPath = `${destinationPath}.tmp-${process.pid}-${randomUUID()}`;
  try {
    await fs.promises.copyFile(sourcePath, temporaryPath, fs.constants.COPYFILE_EXCL);
    const bytes = await fs.promises.readFile(temporaryPath);
    const actualSha = createHash("sha256").update(bytes).digest("hex");
    if (actualSha !== expectedSha256.toLowerCase()) {
      throw new Error(`staged override SHA-256 mismatch: ${sourcePath}`);
    }
    await fs.promises.link(temporaryPath, destinationPath);
    return "promoted";
  } catch (error) {
    let existing;
    try {
      existing = await fs.promises.readFile(destinationPath);
    } catch (readError) {
      if (readError?.code !== "ENOENT") throw readError;
    }
    if (existing) {
      const existingSha = createHash("sha256").update(existing).digest("hex");
      if (existingSha === expectedSha256.toLowerCase()) return "already-present";
      throw new Error(`refusing to replace different override: ${destinationPath}`);
    }
    throw error;
  } finally {
    await fs.promises.rm(temporaryPath, { force: true });
  }
}

async function promoteIncludedEntries(report, requestedHash) {
  const requestedEntry = report.entries.find((entry) => entry.hash === requestedHash);
  if (!requestedEntry) {
    throw new Error(`Shader Lab report omitted requested hash ${requestedHash}`);
  }

  let requestedIncluded = false;
  for (const entry of report.entries) {
    if (!entry.includedInManifest || !entry.csoPath || !entry.csoSha256) {
      writeLog(`JIT_REJECTED hash=${entry.hash} status=${entry.status} reason=${entry.message}`);
      if (entry.status === "pair-incomplete" || entry.status === "compiled-unpaired") {
        retryableHashes.add(entry.hash);
      }
      continue;
    }
    if (!/^[0-9a-f]{16}$/i.test(entry.hash)) {
      throw new Error(`Invalid shader hash in stage report: ${entry.hash}`);
    }
    const sourcePath = path.resolve(entry.csoPath);
    const expectedDir = path.resolve(report.overridesDir);
    if (path.dirname(sourcePath) !== expectedDir ||
        path.basename(sourcePath).toLowerCase() !== `${entry.hash.toLowerCase()}.cso`) {
      throw new Error(`Unexpected staged override path: ${sourcePath}`);
    }
    const stat = await fs.promises.lstat(sourcePath);
    if (!stat.isFile() || stat.isSymbolicLink()) {
      throw new Error(`Staged override is not a regular file: ${sourcePath}`);
    }
    const result = await atomicPromote(
      sourcePath,
      path.join(overridesDir, `${entry.hash.toLowerCase()}.cso`),
      entry.csoSha256,
    );
    writeLog(`JIT_READY hash=${entry.hash.toLowerCase()} status=${entry.status} action=${result}`);
    retryableHashes.delete(entry.hash);
    if (entry.hash === requestedHash) requestedIncluded = true;
  }
  if (!requestedIncluded && requestedEntry.status !== "pair-incomplete" &&
      requestedEntry.status !== "compiled-unpaired") {
    writeLog(`JIT_FAIL hash=${requestedHash} status=${requestedEntry.status}`);
  }
}

async function processHash(hash, reason) {
  const dumpPath = path.join(dumpDir, `${hash}.dxil`);
  await waitForStableFile(dumpPath);
  const dumpBytes = await fs.promises.readFile(dumpPath);
  const actualHash = fnv1a64(dumpBytes).toLowerCase();
  if (actualHash !== hash) {
    throw new Error(`dump hash mismatch for ${hash}: content hashes to ${actualHash}`);
  }

  const logReport = await getLogReport();
  const hashes = new Set([hash]);
  for (const pairedHash of logReport?.psToVsMap[hash] ?? []) hashes.add(pairedHash);
  for (const pairedHash of logReport?.vsToPsMap[hash] ?? []) hashes.add(pairedHash);

  stageSequence++;
  const stagingDir = path.join(
    stagingRoot,
    `${hash}-${Date.now()}-${process.pid}-${stageSequence}`,
  );
  const report = await buildHelaOverrideStage({
    dumpDir,
    stagingDir,
    logPath: logReport ? logPath : undefined,
    baselineOverridesDir: overridesDir,
    bindingMapPath,
    onlyHashes: [...hashes],
    requirePairValidationForPs: true,
  });
  await promoteIncludedEntries(report, hash);
  writeLog(`JIT_PROCESSED hash=${hash} reason=${reason} entries=${report.entries.length} staging=${stagingDir}`);
}

async function drainQueue() {
  if (active) return;
  active = true;
  try {
    while (queued.length) {
      const item = queued.shift();
      queuedHashes.delete(item.hash);
      try {
        await processHash(item.hash, item.reason);
      } catch (error) {
        writeLog(`JIT_FAIL hash=${item.hash} reason=${String(error?.message ?? error)}`);
      }
    }
  } finally {
    active = false;
    if (queued.length) void drainQueue();
  }
}

function retryPendingPairs(reason) {
  for (const hash of retryableHashes) enqueue(hash, reason);
}

function queueDumpFile(name, reason) {
  if (!isShaderFile(name)) return;
  const hash = path.basename(name, ".dxil").toLowerCase();
  enqueue(hash, reason);
  retryPendingPairs("retry-after-new-shader");
}

if (!fs.existsSync(dumpDir) || !fs.statSync(dumpDir).isDirectory()) {
  throw new Error(`HELA_DUMP_DIR is not an existing directory: ${dumpDir}`);
}
if (containsPath(dumpDir, stagingRoot) || containsPath(stagingRoot, dumpDir) ||
    containsPath(dumpDir, overridesDir) || containsPath(overridesDir, dumpDir) ||
    containsPath(overridesDir, stagingRoot) || containsPath(stagingRoot, overridesDir)) {
  throw new Error("Dump, override and staging directories must be separate");
}
await fs.promises.mkdir(overridesDir, { recursive: true });
await fs.promises.mkdir(stagingRoot, { recursive: true });
writeLog(`watching dump=${dumpDir} overrides=${overridesDir} staging=${stagingRoot}`);

const dumpWatcher = fs.watch(dumpDir, (_eventType, filename) => {
  if (filename) queueDumpFile(filename.toString(), "dump-change");
});
dumpWatcher.on("error", (error) => writeLog(`WATCH_ERROR dump=${String(error.message)}`));

for (const name of await fs.promises.readdir(dumpDir)) {
  queueDumpFile(name, "initial-scan");
}

let logWatcher;
if (logPath && fs.existsSync(path.dirname(logPath))) {
  logWatcher = fs.watch(path.dirname(logPath), (_eventType, filename) => {
    if (!filename || filename.toString().toLowerCase() !== path.basename(logPath).toLowerCase()) return;
    if (!logDebounce) {
      logDebounce = setTimeout(() => {
        logDebounce = undefined;
        retryPendingPairs("retry-after-log-change");
      }, 1200);
    }
  });
  logWatcher.on("error", (error) => writeLog(`WATCH_ERROR log=${String(error.message)}`));
} else if (logPath) {
  writeLog(`WATCH_ERROR log-directory-not-found=${path.dirname(logPath)}`);
}

function closeWatchers() {
  dumpWatcher.close();
  logWatcher?.close();
  clearTimeout(logDebounce);
}

process.once("SIGINT", closeWatchers);
process.once("SIGTERM", closeWatchers);
