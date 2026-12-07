'use strict'
// tar 7 compatible facade over tar 8 (vendored at ./node_modules/tar8).
// The npm CLI bundled in the base image calls tar through the tar 7 stream API:
//   tar.t(opt) / tar.list(opt)  -> stream; .end(buffer) parses synchronously,
//     onentry/filter get an entry whose body is read via on('data')/resume()/concat()
//   tar.x(opt) / tar.extract(opt) -> Promise when opt has file/input,
//     otherwise a Writable that emits 'end' once extraction finishes
//   tar.c(opt, files) -> readable stream with .concat(); onWriteEntry may
//     mutate entry.absolute and entry.stat.{size,nlink,mode}
// shortcut: t/list buffer the whole archive, npm only ever calls .end(buffer).
const { Writable, Readable } = require('node:stream')
const fs = require('node:fs')
const t8 = require('./node_modules/tar8')

// tar 7 option names/defaults -> tar 8. tar 7 chmods only when opt.chmod is
// true (noChmod: false is how callers opt in), so keep that default.
const opt8 = (o = {}) => {
  const r = { ...o }
  if (r.onentry) { r.onEntry = r.onentry; delete r.onentry }
  if (r.onReadEntry) { r.onEntry = r.onReadEntry; delete r.onReadEntry }
  r.chmod = r.noChmod === false ? r.chmod !== false : r.chmod === true
  delete r.noChmod
  if (r.noMtime) { r.mtime = undefined; r.noMtime = true }
  return r
}

// A tar 7 ReadEntry over a tar 8 sync entry. The body must be read while the
// reader is still on this entry, which is true for the whole callback.
const syncEntry = (e) => {
  const data = []
  const end = []
  let buf
  let wantBody = false
  let delivered = false
  const read = () => {
    if (buf === undefined) buf = Buffer.from(e.bytes())
    return buf
  }
  const deliver = () => {
    if (delivered) return
    delivered = true
    if (wantBody) {
      const b = read()
      if (b.length) for (const fn of data) fn(b)
    }
    for (const fn of end) fn()
  }
  const api = {
    path: e.path, type: e.type, mode: e.mode, size: e.size, uid: e.uid, gid: e.gid,
    uname: e.uname, gname: e.gname, mtime: e.mtime, atime: e.atime, ctime: e.ctime,
    linkpath: e.linkpath, dev: e.dev, ino: e.ino, nlink: e.nlink, header: e.header,
    get invalid () { return e.invalid },
    set invalid (v) { e.invalid = v },
    on (ev, fn) {
      if (ev === 'data') { data.push(fn); wantBody = true }
      else if (ev === 'end') end.push(fn)
      return api
    },
    once (ev, fn) { return api.on(ev, fn) },
    resume () { wantBody = true; return api },
    pause () { return api },
    pipe (dest) { wantBody = true; return dest },
    // tar 7's ReadEntry is a Minipass: concat() resolves the body later
    concat () {
      wantBody = true
      try { return Promise.resolve(read()) } catch (er) { return Promise.reject(er) }
    },
    bytes () { wantBody = true; return read() },
    _deliver: deliver,
  }
  return api
}

// Parse a buffer with a tar 8 sync reader, giving each entry to `visit` while
// its body is still current. `visit` returns false to skip the entry.
const walk = (input, o, visit) => {
  const reader = t8.entriesSync(input, o)
  for (const e of reader) {
    const w = syncEntry(e)
    const keep = visit(w, e)
    w._deliver()
    if (keep === false) continue
  }
}

const parserSink = () => {
  const errs = []
  const chunks = []
  const sink = {
    on (ev, fn) { if (ev === 'error') errs.push(fn); return sink },
    once (ev, fn) { return sink.on(ev, fn) },
    emit (ev, ...a) { if (ev === 'error') for (const fn of errs) fn(...a); return true },
    end (input) {
      try {
        if (input !== undefined) chunks.push(Buffer.isBuffer(input) ? input : Buffer.from(input))
        sink._parse(Buffer.concat(chunks))
      } catch (er) {
        // No error listener means an unhandled stream error would throw anyway.
        if (!errs.length) throw er
        sink.emit('error', er)
      }
      return sink
    },
    write (c) { chunks.push(c); return sink },
  }
  return sink
}

// tar.t: list entries, calling onentry; body is delivered after the callback
const t = (options = {}) => {
  const onentry = options.onentry || options.onEntry
  const sink = parserSink()
  sink._parse = (input) => walk(input, opt8(options), (w) => { if (onentry) onentry(w) })
  return sink
}

// tar.list: like t, plus filter(path, entry); matching entries are resumed
const list = (options = {}) => {
  const sink = parserSink()
  sink._parse = (input) => {
    const o = opt8(options)
    const filter = o.filter
    const onEntry = o.onEntry
    // Decisions happen in walk, where the entry body is still current.
    if (filter) o.filter = () => true
    walk(input, o, (w) => {
      if (filter && filter(w.path, w) === false) return false
      if (onEntry) onEntry(w)
      w.resume()
      return true
    })
  }
  return sink
}

// tar.x / tar.extract: Promise with file/input, else Writable emitting 'end'
const extract = (options = {}, files) => {
  const o = opt8(options)
  if (o.file || o.input) return t8.extract(o, files)
  const chunks = []
  const stream = new Writable({
    write (chunk, enc, cb) { chunks.push(chunk); cb() },
    final (cb) {
      t8.extract({ ...o, input: Buffer.concat(chunks) }, files).then(
        () => { stream.emit('end'); cb() },
        (er) => { stream.emit('error', er); cb() }
      )
    },
  })
  return stream
}

// tar.c: tar 7 Pack with .concat(); maps pacote's entry.stat/entry.absolute
// mutation onto tar 8's flat WriteEntry fields
const create = (options = {}, files = []) => {
  const o = opt8(options)
  const userOnWrite = o.onWriteEntry
  if (userOnWrite) {
    o.onWriteEntry = async (entry) => {
      const proxy = { ...entry }
      let size = entry.size
      let nlink = entry.nlink
      proxy.stat = {
        get size () { return size },
        set size (v) { size = v; entry.size = v },
        get nlink () { return nlink },
        set nlink (v) { nlink = v; entry.nlink = v },
        get mode () { return entry.mode },
        set mode (v) { entry.mode = v },
      }
      await userOnWrite(proxy)
      if (proxy.absolute && proxy.absolute !== entry.absolute) {
        const body = fs.readFileSync(proxy.absolute)
        entry.body = body
        entry.size = body.length
      }
    }
  }
  const body = t8.create(o, files)
  if (o.file) return body
  const out = Readable.fromWeb(body)
  // tar 7 Pack is a Minipass with concat()
  out.concat = () => new Promise((resolve, reject) => {
    const parts = []
    out.on('data', c => parts.push(c))
    out.on('error', reject)
    out.on('end', () => resolve(Buffer.concat(parts)))
  })
  return out
}

module.exports = {
  ...t8,
  x: extract,
  extract,
  t,
  list,
  c: create,
  create,
}