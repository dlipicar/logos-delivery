## The delivery node's persistent private key: `<state_dir>/node.key`, generated at the
## first `_init` and reused on every later `_init` (plan §3.6, F19, DECISIONS G536).
## Created atomically with mode 0600 (`O_CREAT | O_EXCL | O_CLOEXEC`) and refused if an
## existing file has any group or other permission bits set.
## Linux and macOS only (G546).

{.push raises: [], gcsafe.}

import std/[os, posix]
import pkg/results
import pkg/libp2p/crypto/crypto

const KeyFileName* = "node.key"

proc keyPath*(stateDir: string): string =
  stateDir / KeyFileName

proc writeNew(path: string, bytes: seq[byte]): Result[void, string] =
  let fd = posix.open(cstring(path), O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, 0o600)
  if fd < 0:
    return err("cannot create " & path & ": " & $strerror(errno))
  var done = 0
  while done < bytes.len:
    let n = posix.write(fd, unsafeAddr bytes[done], bytes.len - done)
    if n < 0:
      if errno == EINTR:
        continue
      let e = $strerror(errno)
      discard posix.close(fd)
      discard posix.unlink(cstring(path))
      return err("cannot write " & path & ": " & e)
    done += n
  if posix.fsync(fd) != 0:
    let e = $strerror(errno)
    discard posix.close(fd)
    discard posix.unlink(cstring(path))
    return err("cannot sync " & path & ": " & e)
  if posix.close(fd) != 0:
    return err("cannot close " & path & ": " & $strerror(errno))
  ok()

proc readOwn(path: string): Result[seq[byte], string] =
  var st: Stat
  if posix.lstat(cstring(path), st) != 0:
    return err("cannot stat " & path & ": " & $strerror(errno))
  if not S_ISREG(st.st_mode):
    return err(path & " is not a regular file")
  if (st.st_mode.int and 0o077) != 0:
    return err(
      path & " can be read or written by others (mode 0" &
        $(st.st_mode.int and 0o777) & " decimal): restrict it to 0600 or remove it"
    )
  try:
    let text = readFile(path)
    var bytes = newSeq[byte](text.len)
    for i, c in text:
      bytes[i] = byte(c)
    ok(bytes)
  except CatchableError as e:
    err("cannot read " & path & ": " & e.msg)

proc ensurePrivateDir*(path: string): Result[void, string] =
  ## Ensures `path` exists as a directory with mode 0700.
  try:
    if not dirExists(path):
      createDir(path)
    if posix.chmod(cstring(path), 0o700) != 0:
      return err("cannot chmod 0700 " & path & ": " & $strerror(errno))
    ok()
  except CatchableError as e:
    err("cannot create directory " & path & ": " & e.msg)

proc loadOrCreateKey*(stateDir: string, rng: Rng): Result[PrivateKey, string] =
  ## Returns the node's secp256k1 private key from `<state_dir>/node.key`, generating it
  ## with mode 0600 on first run.
  let path = keyPath(stateDir)
  if fileExists(path) or symlinkExists(path):
    let bytes = ?readOwn(path)
    let key = PrivateKey.init(bytes).valueOr:
      return err(path & " does not hold a valid private key: " & $error)
    return ok(key)
  let key = PrivateKey.random(PKScheme.Secp256k1, rng).valueOr:
    return err("cannot generate node key: " & $error)
  let bytes = key.getBytes().valueOr:
    return err("cannot encode node key: " & $error)
  ?writeNew(path, bytes)
  ok(key)
