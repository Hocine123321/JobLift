#!/usr/bin/env node
// Dependency-free Node.js agent integration for RenderNode.
//
//   RENDERNODE_TOKEN=... node examples/node_agent.mjs http://192.168.1.100:8765 video.mp4
//
// Uses fetch (Node 18+) to upload in chunks, submit a job, wait, and download
// the verified output. Exits non-zero when no worker is available or the job
// fails; call your local encoder in that case.

import { createHash } from "node:crypto";
import { createReadStream, createWriteStream, statSync } from "node:fs";
import { readFile, writeFile } from "node:fs/promises";
import { basename } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

const [serverArg = "http://127.0.0.1:8765", inputArg] = process.argv.slice(2);
if (!inputArg) {
  console.error("usage: node examples/node_agent.mjs <server-url> <input-video>");
  process.exit(2);
}
const base = serverArg.replace(/\/$/, "");
const headers = { Accept: "application/json" };
if (process.env.RENDERNODE_TOKEN) headers.Authorization = `Bearer ${process.env.RENDERNODE_TOKEN}`;

async function api(method, path, body, extra = {}) {
  const init = { method, headers: { ...headers, ...extra } };
  if (body !== undefined) {
    init.body = body;
    init.headers["Content-Type"] = "application/json";
  }
  const response = await fetch(base + path, init);
  const text = await response.text();
  const payload = text ? JSON.parse(text) : null;
  if (!response.ok) {
    const error = new Error(payload?.error?.message || `HTTP ${response.status}`);
    error.code = payload?.error?.code;
    throw error;
  }
  return payload;
}

async function sha256File(path) {
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(path)) hash.update(chunk);
  return hash.digest("hex");
}

async function uploadInput(path) {
  const size = statSync(path).size;
  const sha256 = await sha256File(path);
  const { upload } = await api("POST", "/api/uploads/inputs", { filename: basename(path), size_bytes: size, sha256 });
  const handle = await readFile(path);
  for (let index = 0; index < upload.chunk_count; index += 1) {
    const chunk = handle.subarray(index * upload.chunk_size, (index + 1) * upload.chunk_size);
    const response = await fetch(`${base}/api/uploads/${upload.upload_id}/chunks/${index}`, {
      method: "PUT",
      headers: { ...headers, "Content-Type": "application/octet-stream" },
      body: chunk,
    });
    if (!response.ok) throw new Error(`chunk ${index} failed: HTTP ${response.status}`);
  }
  await api("POST", `/api/uploads/${upload.upload_id}/finalize`);
  return upload.upload_id;
}

async function main() {
  const status = await api("GET", "/api/workers/status");
  if (status.summary.available < 1) {
    console.error("no idle iPhone worker is available; run your local encoder");
    process.exit(3);
  }
  const inputUploadId = await uploadInput(inputArg);
  const job = await api("POST", "/api/jobs", {
    input_upload_id: inputUploadId,
    job_type: "hevc",
    codec: "hevc",
    resolution: "1080p",
    quality: "high",
    metadata: { agent: "node-example" },
  });
  console.log(`submitted ${job.id}`);
  for (;;) {
    const current = await api("GET", `/api/jobs/${job.id}/wait?timeout=30`);
    console.log(`[${current.state}] ${current.stage} ${Math.round(current.progress * 100)}%`);
    if (current.state === "completed") {
      const outPath = current.output.name;
      const response = await fetch(`${base}/api/jobs/${job.id}/output`, { headers });
      if (!response.ok) throw new Error(`download failed: HTTP ${response.status}`);
      await pipeline(Readable.fromWeb(response.body), createWriteStream(outPath));
      const digest = createHash("sha256");
      for await (const chunk of createReadStream(outPath)) digest.update(chunk);
      if (digest.digest("hex") !== current.output.sha256) throw new Error("checksum mismatch after download");
      console.log(`done -> ${outPath}`);
      return;
    }
    if (current.state === "failed" || current.state === "canceled") {
      console.error(`job ${current.state}: ${current.error?.code} ${current.error?.message}`);
      process.exit(1);
    }
  }
}

main().catch((error) => {
  console.error(error.code ? `${error.code}: ${error.message}` : error);
  process.exit(1);
});
