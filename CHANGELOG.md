# Changelog

All notable changes to protobuf are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `pb.json.decode` and `pb.json.decodeLeaky` read long ASCII strings and base64 `bytes` faster and allocate escaped strings once.
- `pb.FieldDescriptor` requires all four fields: a literal names `encoding`,
  `@"packed"`, and `map` too. The `pb.field`, `pb.string`, `pb.bytes`,
  `pb.sint`, `pb.fixed`, `pb.unpacked`, `pb.map`, and `pb.oneof` helpers spell
  them out, so a table built from them is unchanged.
- `pb.Unknown.records` is required; a field that has skipped nothing is now
  `pb.Unknown.empty`: `unknown: pb.Unknown = .empty`.
- `pb.delimited.Reader.started` is required; `pb.delimited.Reader.init` sets
  it, so a reader built with `.init` is unchanged.

### Removed

- `pb.json.Options.base64`, `pb.json.Base64` and `pb.json.base64_std`. Remove the `.base64` option. The protobuf module now depends on `stdx` for base64.

### Fixed

- `pb.json.encode` returns `error.InvalidValue` for malformed UTF-8 in strings and string map keys instead of number arrays.

## [0.3.0] - 2026-12-10

### Fixed

- `pb.json.encode` overflowed its chunk arithmetic on a `bytes` field of 768
  bytes or more. A payload that size is now one chunk of 3 KiB, and a test
  covers a blob larger than a chunk.
- Decoding a repeated field, or an `Unknown` collector, copied the whole array
  for every record, so n elements cost O(n^2) memory, all of it kept by the
  arena: 156 MB for 1000 etcd watch events. It is now O(n): 1.2 MB.

### Added

- `pb.json.Options.base64` and `pb.json.Base64`: the base64 codec for `bytes`
  fields, four functions and no state. The default is `pb.json.base64_std`,
  which is std's scalar codec. A caller with large payloads passes a vectorized
  one, such as `stdx.base64`.

- `pb.map(n)`: marks a repeated entry message as a `map<K, V>`. The binary
  encoding does not change; JSON writes it as one object instead of a list of
  entries, which is what the protobuf JSON mapping requires.
- `pb.json`: `encode`, `decode`, and `decodeLeaky`, the proto3 JSON mapping over
  the same `Descriptor` table. 64-bit integers are strings, `bytes` is base64,
  an enum is its case name, a field name is lowerCamelCase in the output and
  both spellings are accepted in the input. An unknown key is
  `error.UnknownField` unless `Options.ignore_unknown_fields` is set.
- `pb.wkt`: `Timestamp`, `Duration`, the nine wrapper types, `FieldMask`, and
  `Empty`, each with the JSON form that the mapping gives it: an RFC 3339
  string, `"3.5s"`, a bare value, a comma-separated path list, and `{}`.
  `Any`, `Struct`, `Value`, and `ListValue` are not included.
- `pb.oneof()` and `pb.Variants(T)`: a oneof is a `?U` field where `U` is a
  `union(enum)` with a case table. Each case has its own field number, a decode
  keeps the last case on the wire, and a case set to its zero value is still
  written.
- `pb.Unknown`: a struct field of this type keeps every field the table does
  not declare, and `encode` writes them back after the declared fields. A
  known field number with a wire type the field does not take is kept too. The
  field is not part of `Descriptor(T)`.
- `pb.delimited`: `encode`, `writeBytes`, and `Reader`, the varint length prefix
  that separates back-to-back messages on one stream. `Frame.fields` bounds a
  field reader to one message, and `Frame.rest` returns the whole frame.

## [0.2.0] - 2026-11-12

### Changed

- `encode` and `encodedSize` name the message type instead of inferring it:
  `pb.encode(T, value, options, writer)` and
  `pb.encodedSize(T, value, options)`. Existing call sites add the type as
  the first argument.

### Added

- `pb.decodeBorrowed(T, bytes, options)`: decode a message whose strings and
  bytes borrow the input slice, with no allocation and no arena to free.
  `T` must have no repeated field at any depth; that is a compile-time error,
  because an array needs an allocator. `bytes` must outlive the result, which
  for a message read from a stream is until the next read.

## [0.1.0] - 2026-11-10

### Added

- `Reader`, `Writer`, `Tag`, and the wire primitives: varints, zigzag, and the
  four wire types. Fields are read one at a time, with no `.proto` file and no
  generated code.
- The typed layer: `Descriptor`, `field`, `string`, `bytes`, `sint`, `fixed`,
  and `unpacked` describe a plain Zig struct as a message. `encode`,
  `encodedSize`, `decode`, and `decodeFromSlice` read and write it without
  generated code.
- `decodeLeaky` and `decodeFromSliceLeaky` decode into memory the caller owns.
  `Parsed.deinit` frees the arena behind `decode` and `decodeFromSlice`.
- `DecodeOptions.validate_utf8` rejects invalid UTF-8 in `string` fields, and
  `EncodeOptions.write_defaults` writes zero-valued scalar fields.
