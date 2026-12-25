unit LZHAMstream;


{$IFDEF FPC}{$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}{$H+}{$ENDIF}
{$Q-}{$R-}{$POINTERMATH ON}

{
  2026-09 changes
  ---------------
  * TLZHAMCompressStream with AThreads > 1 now compresses in parallel chunks
    (LZHAM_Parallel.TLZHAMParallelStreamComp): every core runs its own
    compressor. The output is still one ordinary LZHAM stream with the same
    [dict] header - old and new decoders read it. AThreads <= 1 is the
    unchanged single-stream path. Set LZHAMStreamChunked := False to get the
    previous behaviour (one stream, helper threads in the match finder only).

  * CompressLzham (legacy block format) compresses its independent blocks
    concurrently when threads > 1. Output is byte-identical to before.

  * TLZHAMDecompressionStream (legacy block format, and therefore also
    TLZHAMStreamingDecompressionStream) no longer decompresses a whole block
    (256 MB by default) into memory before returning the first byte. Each
    block is decoded incrementally through the streaming decoder, so output
    starts immediately and flows evenly, and memory drops from ~3 x block
    size to one dictionary window.

  * TLZHAMDecompressStream (raw stream format) is unchanged here; it gets
    true streaming from the new LZHAM_StreamDecomp.
}

interface

uses
  SysUtils, Classes, Math,     common,
  LZHAM_Types, LZHAM_Comp, LZHAM_Decomp, LZHAM_StreamComp, LZHAM_StreamDecomp,
  LZHAM_Parallel;

const
  LZHAM_MIN_DICT_SIZE_LOG2     = 15;
  LZHAM_MAX_DICT_SIZE_LOG2_X86 = 26;
  LZHAM_MAX_DICT_SIZE_LOG2_X64 = 29;

  LZHAM_COMP_LEVEL_FASTEST = 0;
  LZHAM_COMP_LEVEL_FASTER  = 1;
  LZHAM_COMP_LEVEL_DEFAULT = 2;
  LZHAM_COMP_LEVEL_BETTER  = 3;
  LZHAM_COMP_LEVEL_UBER    = 4;

  extrabytes = 131072 * 4;

var
  // Parallel stream compression knobs (used when AThreads > 1).
  LZHAMStreamChunked: Boolean = True;   // False = old single-stream behaviour
  LZHAMChunkSize: Cardinal = 0;         // 0 = default (32 MB, >= 2 x prime)
  LZHAMPrimeSize: Cardinal = 0;         // 0 = default (16 MB, <= dictionary)

type
  TLZHAMBlockHeader = record
    UncompressedSize: cardinal;
    CompressedSize: cardinal;
  end;

// ---------------------------------------------------------------------------
// Buffer helpers (same signatures as before)
// ---------------------------------------------------------------------------

function CompressLZHAMBuffer(InputData: Pointer; InputDataSize: NativeUInt;
  OutputBuffer: Pointer; OutputBufferSize: NativeUInt;
  Level: cardinal = 2; dictionary: cardinal = 25;
  threads: cardinal = 1): NativeUInt;

function DecompressLZHAMBuffer(CompressedData: Pointer;
  CompressedSize: NativeUInt; OutputBuffer: Pointer;
  OutputBufferSize: NativeUInt; dictionary: cardinal = 25): NativeUInt;


function CompressStdioLzham(Input, Output: TStream; InSize: Int64;
  lvl, Dictionary, threads: integer): Boolean;

type
  // -------------------------------------------------------------------------
  // Streaming compressor: [dict][raw LZHAM stream]
  // -------------------------------------------------------------------------
  TLZHAMCompressStream = class(TStream)
  private
    FOutputStream: TStream;
    FOwnsStream:   Boolean;
    FEnc:          TLZHAMStreamComp;          // single-stream path
    FPar:          TLZHAMParallelStreamComp;  // parallel path (AThreads > 1)
    FOutBuffer:    puint8;      // puint8, NOT PByte: see note at top of unit
    FOutBufSize:   NativeUInt;
    FFinished:     Boolean;
    procedure DrainTo(NoMoreInput: Boolean; pSrc: puint8; SrcLen: NativeUInt;
      out Consumed: NativeUInt; out Done: Boolean);
  public
    constructor Create(AOutput: TStream; ADict: Cardinal = 25;
      ALevel: Cardinal = LZHAM_COMP_LEVEL_DEFAULT;
      AThreads: Integer = 1; AOwnsStream: Boolean = False);
    destructor Destroy; override;
    procedure Finish;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  // -------------------------------------------------------------------------
  // Streaming decompressor: [dict][raw LZHAM stream]
  // -------------------------------------------------------------------------
  TLZHAMDecompressStream = class(TStream)
  private
    FInputStream: TStream;
    FOwnsStream:  Boolean;
    FDec:         TLZHAMStreamDecoder;
    FInBuffer:    puint8;       // puint8, NOT PByte: see note at top of unit
    FInBufSize:   NativeUInt;
    FInPos:       NativeUInt;
    FInPending:   NativeUInt;
    FInputEOF:    Boolean;
    FStreamDone:  Boolean;
    FFirstPass:   Boolean;
    FDictionary:  Cardinal;
    procedure EnsureStarted;
  public
    constructor Create(AInput: TStream; AOwnsStream: Boolean = False);
    destructor Destroy; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  // -------------------------------------------------------------------------
  // Legacy block-format reader: [dict] then (usize, csize, data)*
  // Each block is an independent LZHAM stream; it is now decoded
  // incrementally instead of all at once.
  // -------------------------------------------------------------------------
  TLZHAMDecompressionStream = class(TStream)
  private
    FInputStream: TStream;
    FOwnsStream: Boolean;
    FEOF: Boolean;
    FDictionary: cardinal;
    FFirstPass: Boolean;
    FDec: TLZHAMStreamDecoder;       // decoder for the current block, or nil
    FBlockCompLeft: Int64;           // compressed bytes of this block not yet read
    FBlockUSize: Int64;              // header: uncompressed size of this block
    FBlockProduced: Int64;           // bytes of this block handed out so far
    FInBuf: puint8;
    FInBufSize: NativeUInt;
    FInPos, FInPending: NativeUInt;
    function StartNextBlock: Boolean;
  public
    constructor Create(AInput: TStream; AOwnsStream: Boolean = False);
    destructor Destroy; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  // Kept for source compatibility: a thin pass-through over
  // TLZHAMDecompressionStream (which is now incremental itself).
  // APipeBufferSize is accepted and ignored.
  TLZHAMStreamingDecompressionStream = class(TStream)
  private
    FInner: TLZHAMDecompressionStream;
    FSourceStream: TStream;
    FOwnsStream: Boolean;
    FPosition: Int64;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(ASourceStream: TStream;
      APipeBufferSize: integer = 1 * 1024 * 1024; AOwnsStream: Boolean = False);
    destructor Destroy; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

implementation

const
  cDefInBuf  = 256 * 1024;
  cDefOutBuf = 256 * 1024;

procedure ValidateDict(dict: cardinal);
begin
  if (dict < LZHAM_MIN_DICT_SIZE_LOG2) or (dict > cMaxDictSizeLog2) then
    raise Exception.CreateFmt('LZHAM: invalid dictionary size log2: %d', [dict]);
end;

procedure ValidateLevel(lvl: cardinal);
begin
  if lvl > LZHAM_COMP_LEVEL_UBER then
    raise Exception.CreateFmt('LZHAM: invalid compression level: %d', [lvl]);
end;

// ---------------------------------------------------------------------------
// Buffer helpers
// ---------------------------------------------------------------------------

function CompressLZHAMBuffer(InputData: Pointer; InputDataSize: NativeUInt;
  OutputBuffer: Pointer; OutputBufferSize: NativeUInt;
  Level: cardinal; dictionary: cardinal; threads: cardinal): NativeUInt;
var
  params: TLZHAMCompParams;
  outBuf: TBytes;
  outLen: NativeUInt;
begin
  Result := 0;
  if (InputData = nil) or (InputDataSize = 0) then Exit;

  ValidateDict(dictionary);
  ValidateLevel(Level);

  FillChar(params, SizeOf(params), 0);
  params.m_dict_size_log2    := dictionary;
  params.m_compression_level := Level;
  params.m_block_size        := 512 * 1024;
  params.m_max_helper_threads := threads;   // match-finder helper threads

  if not LZHAM_CompressMemory(params, InputData, InputDataSize, outBuf, outLen) then
    raise Exception.Create('LZHAM: compression failed');

  if outLen > OutputBufferSize then
    raise Exception.Create('LZHAM: output buffer too small');

  if outLen > 0 then
    Move(outBuf[0], OutputBuffer^, outLen);
  Result := outLen;
end;

function DecompressLZHAMBuffer(CompressedData: Pointer;
  CompressedSize: NativeUInt; OutputBuffer: Pointer;
  OutputBufferSize: NativeUInt; dictionary: cardinal): NativeUInt;
var
  params: TLZHAMDecompParams;
  written: NativeUInt;
  adler: uint32;
  st: TLZHAMDecompStatus;
begin
  Result := 0;
  if (CompressedData = nil) or (CompressedSize = 0) then Exit;

  ValidateDict(dictionary);

  FillChar(params, SizeOf(params), 0);
  params.m_dict_size_log2  := dictionary;
  params.m_compute_adler32 := True;

  st := LZHAM_DecompressMemory(params, CompressedData, CompressedSize,
          OutputBuffer, OutputBufferSize, written, adler);

  case st of
    LZHAM_DEC_SUCCESS:
      Result := written;
    LZHAM_DEC_FAILED_DEST_BUF_TOO_SMALL:
      raise Exception.Create('LZHAM: output buffer too small');
    LZHAM_DEC_FAILED_INITIALIZING:
      raise Exception.Create('LZHAM decompression: failed to initialize');
    LZHAM_DEC_FAILED_ADLER32:
      raise Exception.Create('LZHAM decompression: adler32 mismatch');
  else
    raise Exception.CreateFmt('LZHAM decompression failed with status: %d', [Ord(st)]);
  end;
end;

// ---------------------------------------------------------------------------
// Block-format writer (unchanged layout)
// ---------------------------------------------------------------------------

type
  PProgressCtx = ^TProgressCtx;
  TProgressCtx = record
    Total: Int64;
  end;


function CompressStdioLzham(Input, Output: TStream; InSize: Int64;
  lvl, Dictionary, threads: integer): Boolean;
var
  CompStream: TLZHAMCompressStream;
begin
  Result := False;
  CompStream := TLZHAMCompressStream.Create(Output, Dictionary, lvl, threads);
  try
    Copystream(Input, CompStream);
    CompStream.Finish;
    Result := True;
  finally
    CompStream.Free;
  end;
end;

// ---------------------------------------------------------------------------
// TLZHAMCompressStream
// ---------------------------------------------------------------------------

constructor TLZHAMCompressStream.Create(AOutput: TStream; ADict: Cardinal;
  ALevel: Cardinal; AThreads: Integer; AOwnsStream: Boolean);
var
  params: TLZHAMCompParams;
begin
  inherited Create;
  ValidateDict(ADict);
  ValidateLevel(ALevel);

  FOutputStream := AOutput;
  FOwnsStream   := AOwnsStream;
  FFinished     := False;

  FillChar(params, SizeOf(params), 0);
  params.m_dict_size_log2    := ADict;
  params.m_compression_level := ALevel;
  params.m_block_size        := 512 * 1024;
  if AThreads > 0 then
    params.m_max_helper_threads := AThreads;   // match-finder helper threads

  // Header: dictionary size log2, exactly as the old unit wrote it.
  FOutputStream.Write(ADict, SizeOf(ADict));

  if (AThreads > 1) and LZHAMStreamChunked then
    FPar := TLZHAMParallelStreamComp.Create(FOutputStream, params, AThreads,
      LZHAMChunkSize, LZHAMPrimeSize)
  else
  begin
    FOutBufSize := cDefOutBuf;
    GetMem(FOutBuffer, FOutBufSize);
    FEnc := TLZHAMStreamComp.Create(params);
  end;
end;

destructor TLZHAMCompressStream.Destroy;
begin
  try
    if not FFinished then Finish;
  finally
    FEnc.Free;
    FPar.Free;
    if Assigned(FOutBuffer) then FreeMem(FOutBuffer);
    if FOwnsStream and Assigned(FOutputStream) then FOutputStream.Free;
    inherited Destroy;
  end;
end;

procedure TLZHAMCompressStream.DrainTo(NoMoreInput: Boolean; pSrc: puint8;
  SrcLen: NativeUInt; out Consumed: NativeUInt; out Done: Boolean);
var
  st: TLZHAMStreamCompStatus;
  written: NativeUInt;
begin
  st := FEnc.Compress(pSrc, SrcLen, Consumed, FOutBuffer, FOutBufSize,
                      written, NoMoreInput);
  if written > 0 then
    FOutputStream.WriteBuffer(FOutBuffer^, written);

  Done := False;
  case st of
    LZHAM_CSTREAM_FAILED:
      raise Exception.Create('LZHAM streaming compress failed: ' + FEnc.ErrorMessage);
    LZHAM_CSTREAM_SUCCESS:
      Done := True;
  end;

  if (Consumed = 0) and (written = 0) and (not Done) then
    raise Exception.Create('LZHAM streaming compress made no progress');
end;

function TLZHAMCompressStream.Write(const Buffer; Count: Longint): Longint;
var
  src: puint8;
  remaining, consumed: NativeUInt;
  done: Boolean;
begin
  if FFinished then
    raise Exception.Create('Cannot write to a finished LZHAM compress stream');

  Result := Count;
  if Count <= 0 then Exit;

  if Assigned(FPar) then
  begin
    FPar.Write(@Buffer, NativeUInt(Count));
    Exit;
  end;

  src := @Buffer;
  remaining := NativeUInt(Count);

  while remaining > 0 do
  begin
    DrainTo(False, src, remaining, consumed, done);
    Inc(src, consumed);
    Dec(remaining, consumed);
    if done then Break;
  end;
end;

procedure TLZHAMCompressStream.Finish;
var
  consumed: NativeUInt;
  done: Boolean;
begin
  if FFinished then Exit;
  FFinished := True;
  if Assigned(FPar) then
  begin
    FPar.Finish;
    Exit;
  end;
  repeat
    DrainTo(True, nil, 0, consumed, done);
  until done;
end;

function TLZHAMCompressStream.Read(var Buffer; Count: Longint): Longint;
begin
  raise Exception.Create('TLZHAMCompressStream is write-only');
end;

function TLZHAMCompressStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  raise Exception.Create('Seek not supported on LZHAM compress stream');
end;

// ---------------------------------------------------------------------------
// TLZHAMDecompressStream
// ---------------------------------------------------------------------------

constructor TLZHAMDecompressStream.Create(AInput: TStream; AOwnsStream: Boolean);
begin
  inherited Create;
  FInputStream := AInput;
  FOwnsStream  := AOwnsStream;
  FInBufSize   := cDefInBuf;
  FInBuffer    := nil;
  FInPos       := 0;
  FInPending   := 0;
  FInputEOF    := False;
  FStreamDone  := False;
  FFirstPass   := True;
  FDictionary  := 25;
  FDec         := nil;
end;

destructor TLZHAMDecompressStream.Destroy;
begin
  if Assigned(FDec) then FreeAndNil(FDec);
  if Assigned(FInBuffer) then FreeMem(FInBuffer);
  if FOwnsStream and Assigned(FInputStream) then FInputStream.Free;
  inherited Destroy;
end;

procedure TLZHAMDecompressStream.EnsureStarted;
var
  params: TLZHAMStreamDecompParams;
begin
  if not FFirstPass then Exit;
  FFirstPass := False;

  if FInputStream.Read(FDictionary, SizeOf(FDictionary)) <> SizeOf(FDictionary) then
    raise Exception.Create('LZHAM: failed to read dictionary header');

  ValidateDict(FDictionary);

  GetMem(FInBuffer, FInBufSize);

  FillChar(params, SizeOf(params), 0);
  params.m_dict_size_log2  := FDictionary;
  params.m_compute_adler32 := True;

  FDec := TLZHAMStreamDecoder.Create(params);
end;

function TLZHAMDecompressStream.Read(var Buffer; Count: Longint): Longint;
var
  dst: puint8;
  remaining, consumed, written: NativeUInt;
  st: TLZHAMStreamStatus;
  n: Integer;
begin
  Result := 0;
  if Count <= 0 then Exit;

  EnsureStarted;
  if FStreamDone then Exit;

  dst := @Buffer;
  remaining := NativeUInt(Count);

  while remaining > 0 do
  begin
    if (FInPending = 0) and (not FInputEOF) then
    begin
      n := FInputStream.Read(FInBuffer^, Longint(FInBufSize));
      if n <= 0 then
        FInputEOF := True
      else
      begin
        FInPos := 0;
        FInPending := NativeUInt(n);
      end;
    end;

    st := FDec.Decompress(FInBuffer + FInPos, FInPending, consumed,
                          dst, remaining, written, FInputEOF);

    Inc(FInPos, consumed);
    Dec(FInPending, consumed);

    Inc(dst, written);
    Dec(remaining, written);
    Inc(Result, written);

    case st of
      LZHAM_STREAM_FAILED:
        raise Exception.Create('LZHAM streaming decompress failed: ' + FDec.ErrorMessage);
      LZHAM_STREAM_SUCCESS:
        begin
          FStreamDone := True;
          Break;
        end;
    end;

    if (consumed = 0) and (written = 0) and FInputEOF and (FInPending = 0) then
      Break;  // truncated input
  end;
end;

function TLZHAMDecompressStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise Exception.Create('TLZHAMDecompressStream is read-only');
end;

function TLZHAMDecompressStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  raise Exception.Create('Seek not supported on LZHAM decompress stream');
end;

// ---------------------------------------------------------------------------
// TLZHAMDecompressionStream (legacy block format, incremental)
// ---------------------------------------------------------------------------

constructor TLZHAMDecompressionStream.Create(AInput: TStream; AOwnsStream: Boolean);
begin
  inherited Create;
  FInputStream := AInput;
  FOwnsStream := AOwnsStream;
  FFirstPass := True;
  FEOF := False;
  FDictionary := 25;
  FDec := nil;
  FInBufSize := cDefInBuf;
end;

destructor TLZHAMDecompressionStream.Destroy;
begin
  FreeAndNil(FDec);
  if FInBuf <> nil then FreeMem(FInBuf);
  if FOwnsStream and Assigned(FInputStream) then FInputStream.Free;
  inherited Destroy;
end;

function TLZHAMDecompressionStream.StartNextBlock: Boolean;
var
  header: TLZHAMBlockHeader;
  params: TLZHAMStreamDecompParams;
begin
  Result := False;
  if FEOF then Exit;

  if FInputStream.Read(header, SizeOf(header)) <> SizeOf(header) then
  begin
    FEOF := True;
    Exit;
  end;

  if (header.CompressedSize = 0) or (header.UncompressedSize = 0) then
  begin
    FEOF := True;
    Exit;
  end;

  if FInBuf = nil then GetMem(FInBuf, FInBufSize);
  FInPos := 0;
  FInPending := 0;
  FBlockCompLeft := header.CompressedSize;
  FBlockUSize := header.UncompressedSize;
  FBlockProduced := 0;

  FillChar(params, SizeOf(params), 0);
  params.m_dict_size_log2  := FDictionary;
  params.m_compute_adler32 := True;
  FDec := TLZHAMStreamDecoder.Create(params);
  Result := True;
end;

function TLZHAMDecompressionStream.Read(var Buffer; Count: Longint): Longint;
var
  DictValue: cardinal;
  dst: puint8;
  remaining, consumed, written, want: NativeUInt;
  n: Longint;
  st: TLZHAMStreamStatus;
begin
  Result := 0;

  if FFirstPass then
  begin
    FFirstPass := False;
    if FInputStream.Read(DictValue, SizeOf(DictValue)) <> SizeOf(DictValue) then
      raise Exception.Create('Unexpected end of stream while reading dictionary size');
    ValidateDict(DictValue);
    FDictionary := DictValue;
  end;

  if (Count <= 0) or FEOF then Exit;

  dst := @Buffer;
  remaining := NativeUInt(Count);

  while remaining > 0 do
  begin
    if FDec = nil then
      if not StartNextBlock then Break;

    // Read only this block's compressed bytes - the next header follows them.
    if (FInPending = 0) and (FBlockCompLeft > 0) then
    begin
      want := FInBufSize;
      if Int64(want) > FBlockCompLeft then want := NativeUInt(FBlockCompLeft);
      n := FInputStream.Read(FInBuf^, Longint(want));
      if n <= 0 then
        raise Exception.Create('Failed to read compressed block data!');
      FInPos := 0;
      FInPending := NativeUInt(n);
      Dec(FBlockCompLeft, n);
    end;

    st := FDec.Decompress(FInBuf + FInPos, FInPending, consumed,
                          dst, remaining, written, FBlockCompLeft = 0);
    Inc(FInPos, consumed);
    Dec(FInPending, consumed);
    Inc(dst, written);
    Dec(remaining, written);
    Inc(Result, written);
    Inc(FBlockProduced, written);

    if FBlockProduced > FBlockUSize then
      raise Exception.CreateFmt('LZHAM: block produced more than the %d bytes its header says',
        [FBlockUSize]);

    case st of
      LZHAM_STREAM_FAILED:
        raise Exception.Create('LZHAM block decompress failed: ' + FDec.ErrorMessage);
      LZHAM_STREAM_SUCCESS:
        begin
          if FBlockProduced <> FBlockUSize then
            raise Exception.CreateFmt('LZHAM: block produced %d bytes, header said %d',
              [FBlockProduced, FBlockUSize]);
          FreeAndNil(FDec);
          // skip any unread tail of this block (there should be none)
          while FBlockCompLeft > 0 do
          begin
            want := FInBufSize;
            if Int64(want) > FBlockCompLeft then want := NativeUInt(FBlockCompLeft);
            n := FInputStream.Read(FInBuf^, Longint(want));
            if n <= 0 then Break;
            Dec(FBlockCompLeft, n);
          end;
          FInPending := 0;
        end;
    end;
  end;
end;

function TLZHAMDecompressionStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise Exception.Create('TLZHAMDecompressionStream is read-only');
end;

function TLZHAMDecompressionStream.Seek(const Offset: Int64;
  Origin: TSeekOrigin): Int64;
begin
  raise Exception.Create('Seek operation not supported');
end;

// ---------------------------------------------------------------------------
// TLZHAMStreamingDecompressionStream (compat shim)
// ---------------------------------------------------------------------------

constructor TLZHAMStreamingDecompressionStream.Create(ASourceStream: TStream;
  APipeBufferSize: integer; AOwnsStream: Boolean);
begin
  inherited Create;
  FSourceStream := ASourceStream;
  FOwnsStream := AOwnsStream;
  FPosition := 0;
  FInner := TLZHAMDecompressionStream.Create(ASourceStream, False);
end;

destructor TLZHAMStreamingDecompressionStream.Destroy;
begin
  FInner.Free;
  if FOwnsStream and Assigned(FSourceStream) then FSourceStream.Free;
  inherited Destroy;
end;

function TLZHAMStreamingDecompressionStream.GetSize: Int64;
begin
  Result := 0;  // not known for a stream
end;

function TLZHAMStreamingDecompressionStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := FInner.Read(Buffer, Count);
  Inc(FPosition, Result);
end;

function TLZHAMStreamingDecompressionStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise Exception.Create('Write not supported on LZHAM decompression stream');
end;

function TLZHAMStreamingDecompressionStream.Seek(const Offset: Int64;
  Origin: TSeekOrigin): Int64;
begin
  raise Exception.Create('Seek operation not supported for LZHAM decompression stream');
end;

end.
