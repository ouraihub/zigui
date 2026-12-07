import { readFile } from "node:fs/promises";

const defaultSource = new URL("./forma-wasm.wasm", import.meta.url);
const encoder = new TextEncoder();
const decoder = new TextDecoder();
let defaultEngine;

class FormaEngine {
  constructor({ exports }) {
    this.exports = exports;
    this.memory = exports.memory;
  }

  _readResultBytes() {
    const abi = this.exports;
    const bytes = new Uint8Array(this.memory.buffer, abi.forma_result_ptr(), abi.forma_result_len()).slice();
    if (abi.forma_result_is_err()) throw new Error(decoder.decode(bytes));
    return bytes;
  }

  _readResultString() {
    return decoder.decode(this._readResultBytes());
  }

  _call(name, id, strings, ...options) {
    const abi = this.exports;
    const buffers = [];
    try {
      for (const text of strings) {
        const bytes = encoder.encode(text);
        const ptr = abi.forma_alloc(bytes.length);
        buffers.push(ptr, bytes.length);
        new Uint8Array(this.memory.buffer, ptr, bytes.length).set(bytes);
      }
      abi[name](id, ...buffers, ...options);
      return this._readResultBytes();
    } finally {
      for (let i = 0; i < buffers.length; i += 2) abi.forma_dealloc(buffers[i], buffers[i + 1]);
    }
  }

  spec({ dialect = "pipe", gbnf = false } = {}) {
    this.exports.forma_spec(Number(dialect === "compact"), Number(gbnf));
    return this._readResultString();
  }

  createSession() {
    const id = this.exports.forma_session_new();
    if (!id) this._readResultBytes(); // Throws the allocation diagnostic.
    return new FormaSession(this, id);
  }
}

export class FormaSession {
  constructor(engine, id) {
    this._engine = engine;
    this._id = id;
  }

  _call(name, strings, ...options) {
    if (!this._id) throw new Error("FormaSession has been freed");
    return this._engine._call(name, this._id, strings, ...options);
  }

  eval(code, { dialect = "pipe", strict = true } = {}) {
    return JSON.parse(decoder.decode(this._call("forma_session_eval", [code], Number(dialect === "compact"), Number(strict))));
  }

  inspect() {
    return JSON.parse(decoder.decode(this._call("forma_session_inspect", [])));
  }

  tx(action, tag = "default") {
    return decoder.decode(this._call("forma_session_tx", [action, tag]));
  }

  exportBytes(format, { part = "", size = 512 } = {}) {
    return this._call("forma_session_export", [format, part], size);
  }

  invariants(part = "") {
    return JSON.parse(decoder.decode(this._call("forma_session_invariants", [part])));
  }

  free() {
    if (!this._id) return;
    this._engine.exports.forma_session_free(this._id);
    this._id = 0;
  }
}

export async function loadForma(source = defaultSource) {
  async function instantiate() {
    const bytes = ArrayBuffer.isView(source) || source instanceof ArrayBuffer ? source : await readFile(source);
    return new FormaEngine((await WebAssembly.instantiate(bytes)).instance);
  }
  if (source !== defaultSource) return instantiate();
  return defaultEngine ??= instantiate().catch(err => {
    defaultEngine = undefined;
    throw err;
  });
}

async function withSession(fn) {
  const session = (await loadForma()).createSession();
  try {
    return fn(session);
  } finally {
    session.free();
  }
}

export function evalPipe(code, options) {
  return withSession(session => session.eval(code, options));
}

export function exportMesh(code, format = "glb", options) {
  return withSession(session => {
    session.eval(code, options);
    return session.exportBytes(format, options);
  });
}

export function renderPng(code, size = 512, options) {
  return exportMesh(code, "png", { ...options, size });
}

export async function drawSvg(code, options) {
  return decoder.decode(await exportMesh(code, "svg", options));
}

export async function getSpec(options) {
  return (await loadForma()).spec(options);
}
