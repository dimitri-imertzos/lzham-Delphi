unit LZHAM_StreamDecomp;
{
  LZHAM_StreamDecomp.pas  -- PIPELINED streaming decompressor

  Public API unchanged:
     status := dec.Decompress(pIn, in_size, in_consumed,
                              pOut, out_cap, out_written, no_more_input);
  returning NEEDS_MORE_INPUT / HAS_MORE_OUTPUT / NOT_FINISHED / SUCCESS / FAILED.

  ---------------------------------------------------------------------------
  WHY THE OLD VERSION WAS NOT REALLY STREAMING
  ---------------------------------------------------------------------------
  The decoder writes into a circular window of dict_size bytes. The old code
  copied that window to the caller in only three places: when the write
  cursor wrapped (i.e. every dict_size bytes), at sync blocks, and at the end
  of the stream. Normal streams contain no sync blocks, so nothing at all came
  out until one whole dictionary (32 MB for dict 25, 512 MB for dict 29) had
  been decoded, and after that the output arrived in dictionary-sized bursts.
  That is exactly the "2-3 seconds before anything happens, then chunks"
  behaviour. The reference C++ buffered mode behaves the same way.

  On top of that the worker thread and the caller ran in lock-step: every
  Decompress() call handed control to the worker and waited for it to yield,
  so decoding, Adler-32 and whatever the caller does with the data never
  overlapped.

  ---------------------------------------------------------------------------
  HOW THIS VERSION WORKS
  ---------------------------------------------------------------------------
  * The dictionary window is also the output ring buffer. The worker publishes
    how far it has written (FProduced) every cPublishBytes (32 KB), at sync
    blocks, before it waits for input, and at the end. The caller copies out
    whatever lies between FConsumed and FProduced. The first bytes are
    available after ~32 KB of decoding instead of after dict_size bytes.
  * The worker runs AHEAD of the caller: it only stops when it would overwrite
    bytes the caller has not taken yet (a full window ahead) or when it runs
    out of input. While the caller is busy with the previous buffer, the next
    one is already being decoded.
  * Input is copied into a small queue of slabs (8 x 256 KB), so the worker
    also has input in hand while the caller is away. All TStream access stays
    on the caller's thread - the worker never touches the caller's streams.
  * Adler-32 is computed on the caller's side as the bytes are copied out,
    which takes it off the decode thread.
  * Raw (stored) blocks are copied straight from the input buffer instead of
    one get_bits(8) call per byte - much faster on incompressible data.

  The decode logic itself (models, block parsing, match copy) is unchanged and
  bit-exact; only where the bytes go and when they are handed over changed.

  Requires: Classes + SyncObjs. Target: Delphi / FPC 3.2.2.
}

{$IFDEF FPC}{$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}{$H+}{$ENDIF}
{$Q-}{$R-}{$POINTERMATH ON}

interface

uses
  SysUtils, Classes, SyncObjs,
  LZHAM_Types, LZHAM_Checksum, LZHAM_PrefixCoding, LZHAM_SymbolCodec;

type
  TLZHAMStreamStatus = (
    LZHAM_STREAM_NOT_FINISHED,     // made progress, call again
    LZHAM_STREAM_HAS_MORE_OUTPUT,  // output buffer full, call again with fresh out
    LZHAM_STREAM_NEEDS_MORE_INPUT, // decoder is (about to be) starved: supply input
    LZHAM_STREAM_SUCCESS,          // stream fully decoded and fully handed out
    LZHAM_STREAM_FAILED
  );

  TLZHAMStreamDecompParams = record
    m_dict_size_log2: uint;
    m_table_update_rate: uint;
    m_compute_adler32: Boolean;
  end;

  TLZHAMInSlab = record
    Data: puint8;
    Len:  NativeUInt;
  end;

  TLZHAMStreamDecoder = class
  private
    FParams: TLZHAMStreamDecompParams;

    // ---- output ring (= dictionary window) --------------------------------
    FDict: puint8;               // GetMem, not SetLength: no 2^dict zero-fill
    FDictSize: uint;
    FDictSizeMask: uint;
    FProduced: Integer;          // worker: total bytes written (mod 2^32)
    FConsumed: Integer;          // caller: total bytes handed out (mod 2^32)
    FWorkerWaitingSpace: Integer;
    FCallerWaiting: Integer;

    // ---- input slab queue (guarded by FLock) -------------------------------
    FLock: TCriticalSection;
    FSlabs: array of TLZHAMInSlab;
    FSlabCap: NativeUInt;
    FHead: Integer;              // first published, not-yet-taken slab
    FFilled: Integer;            // published slabs not yet taken by the worker
    FInUse: Boolean;             // worker holds the slab just before FHead
    FInputEOF: Boolean;
    FWorkerWaitingInput: Boolean;
    FEOFMarked: Boolean;         // caller side copy of "EOF was pushed"
    FPhantomReads: Integer;      // worker: refills attempted past end of input

    // ---- signalling --------------------------------------------------------
    FWorkerEvent: TEvent;        // caller -> worker: input / space / abort
    FCallerEvent: TEvent;        // worker -> caller: output / needs input / done
    FWorker: TThread;
    FAborting: Boolean;

    // ---- worker results (valid once FDone <> 0) ----------------------------
    FDone: Integer;
    FFailed: Boolean;
    FErrMsg: string;
    FFileAdler32: uint32;

    // ---- caller-side state -------------------------------------------------
    FComputedAdler32: uint32;
    FTotalOut: Int64;
    FResultReported: Boolean;
    FFinalStatus: TLZHAMStreamStatus;
    FSeedLen: Cardinal;          // bytes of pre-loaded history (0 = none)

    procedure WorkerBody;
    function  TakeNextSlab(out p: puint8; out n: NativeUInt): Boolean;
    procedure PublishProduced(total: Cardinal);
    function  WaitForSpace(lap_base: Cardinal; ofs: uint): Int64;
    procedure CheckAbort;
    function  PushInput(pIn: puint8; in_size: NativeUInt; no_more_input: Boolean): NativeUInt;
    function  DrainOutput(pOut: puint8; out_cap: NativeUInt): NativeUInt;
    procedure SignalCaller;
  public
    constructor Create(const params: TLZHAMStreamDecompParams); overload;
    // Pre-loads the window with history the stream may reference ("seed
    // dictionary"); only the last dict_size bytes matter. The seed itself is
    // not output. Used to verify a parallel chunk against its primed history.
    constructor Create(const params: TLZHAMStreamDecompParams;
      pSeed: puint8; seedLen: NativeUInt); overload;
    destructor Destroy; override;

    function Decompress(pIn: puint8; in_size: NativeUInt; out in_consumed: NativeUInt;
      pOut: puint8; out_cap: NativeUInt; out out_written: NativeUInt;
      no_more_input: Boolean): TLZHAMStreamStatus;

    function GetAdler32: uint32;
    property TotalOut: Int64 read FTotalOut;
    property ErrorMessage: string read FErrMsg;
  end;

implementation

const
  LZHAM_DEFAULT_TABLE_UPDATE_RATE = 8;
  cPublishBytes = 32 * 1024;     // hand output to the caller at least this often
  cNumSlabs     = 8;
  cSlabSize     = 256 * 1024;

var
  g_ZeroPad: array[0..15] of uint8;   // zero-initialised global, read-only use

type
  ELZHAMAbort = class(Exception);

  TLZHAMWorkerThread = class(TThread)
  private
    FDec: TLZHAMStreamDecoder;
  protected
    procedure Execute; override;
  public
    constructor Create(dec: TLZHAMStreamDecoder);
  end;

// ---------------------------------------------------------------------------
// Portable full-barrier atomics (32-bit, so they are atomic on Win32 too).
// ---------------------------------------------------------------------------
function ALoad(var x: Integer): Integer; inline;
begin
{$IFDEF FPC}
  Result := InterlockedCompareExchange(x, 0, 0);
{$ELSE}
  Result := AtomicCmpExchange(x, 0, 0);
{$ENDIF}
end;

procedure AStore(var x: Integer; v: Integer); inline;
begin
{$IFDEF FPC}
  InterlockedExchange(x, v);
{$ELSE}
  AtomicExchange(x, v);
{$ENDIF}
end;

// ---------------------------------------------------------------------------

constructor TLZHAMWorkerThread.Create(dec: TLZHAMStreamDecoder);
begin
  FDec := dec;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TLZHAMWorkerThread.Execute;
begin
  try
    FDec.WorkerBody;
  except
    on E: ELZHAMAbort do
    begin
      FDec.FFailed := True;
      if FDec.FErrMsg = '' then FDec.FErrMsg := 'LZHAM: decoder aborted';
    end;
    on E: Exception do
    begin
      FDec.FFailed := True;
      FDec.FErrMsg := E.ClassName + ': ' + E.Message;
    end;
  end;
  // Publish "done" last; the caller reads FFailed/FErrMsg/FFileAdler32 only
  // after it has seen FDone <> 0.
  AStore(FDec.FDone, 1);
  FDec.FCallerEvent.SetEvent;
end;

// ---------------------------------------------------------------------------

constructor TLZHAMStreamDecoder.Create(const params: TLZHAMStreamDecompParams);
begin
  Create(params, nil, 0);
end;

constructor TLZHAMStreamDecoder.Create(const params: TLZHAMStreamDecompParams;
  pSeed: puint8; seedLen: NativeUInt);
var
  i: Integer;
  k, pos: NativeUInt;
begin
  inherited Create;
  FParams := params;

  if (params.m_dict_size_log2 < cMinDictSizeLog2) or
     (params.m_dict_size_log2 > cMaxDictSizeLog2) then
    raise Exception.CreateFmt('LZHAM: invalid dict_size_log2 %d (must be %d..%d)',
      [params.m_dict_size_log2, cMinDictSizeLog2, cMaxDictSizeLog2]);

  FDictSize := uint32(1) shl params.m_dict_size_log2;
  FDictSizeMask := FDictSize - 1;
  // Not zero-filled on purpose: every byte is written before it is read, and
  // zeroing 512 MB (dict 29) up front costs time and commits all of it at once.
  GetMem(FDict, FDictSize);

  FSlabCap := cSlabSize;
  SetLength(FSlabs, cNumSlabs);
  for i := 0 to cNumSlabs - 1 do
  begin
    GetMem(FSlabs[i].Data, FSlabCap);
    FSlabs[i].Len := 0;
  end;

  // Seed: place the last dict_size seed bytes where the window expects them
  // and start both counters at the seed length, so the worker continues the
  // stream as if it had just produced (and handed out) those bytes.
  if (pSeed <> nil) and (seedLen > 0) then
  begin
    if seedLen > $7FFFFFFF then
      raise Exception.Create('LZHAM: seed too large');
    k := seedLen;
    if k > FDictSize then k := FDictSize;
    for i := 0 to Integer(k) - 1 do
    begin
      pos := (seedLen - k + NativeUInt(i)) and FDictSizeMask;
      FDict[pos] := pSeed[seedLen - k + NativeUInt(i)];
    end;
    FSeedLen := Cardinal(seedLen);
    FProduced := Integer(FSeedLen);
    FConsumed := Integer(FSeedLen);
  end;

  FComputedAdler32 := cInitAdler32;
  FLock := TCriticalSection.Create;
  FWorkerEvent := TEvent.Create(nil, False, False, '');  // auto-reset
  FCallerEvent := TEvent.Create(nil, False, False, '');  // auto-reset
  FWorker := TLZHAMWorkerThread.Create(Self);
end;

destructor TLZHAMStreamDecoder.Destroy;
var
  i: Integer;
begin
  if Assigned(FWorker) then
  begin
    FAborting := True;
    FWorkerEvent.SetEvent;   // every wait in the worker rechecks FAborting
    FWorker.WaitFor;
    FWorker.Free;
    FWorker := nil;
  end;
  for i := 0 to Length(FSlabs) - 1 do
    if FSlabs[i].Data <> nil then FreeMem(FSlabs[i].Data);
  SetLength(FSlabs, 0);
  FWorkerEvent.Free;
  FCallerEvent.Free;
  FLock.Free;
  if FDict <> nil then FreeMem(FDict);
  inherited Destroy;
end;

function TLZHAMStreamDecoder.GetAdler32: uint32;
begin
  if FParams.m_compute_adler32 then Result := FComputedAdler32
  else Result := FFileAdler32;
end;

procedure TLZHAMStreamDecoder.CheckAbort;
begin
  if FAborting then raise ELZHAMAbort.Create('LZHAM: decoder aborted');
end;

procedure TLZHAMStreamDecoder.SignalCaller;
begin
  if ALoad(FCallerWaiting) <> 0 then FCallerEvent.SetEvent;
end;

// Worker: make [.. total) visible to the caller.
procedure TLZHAMStreamDecoder.PublishProduced(total: Cardinal);
begin
  AStore(FProduced, Integer(total));
  SignalCaller;
end;

// Worker: block until writing dict offset `ofs` (in the lap starting at total
// position lap_base) would not overwrite bytes the caller has not taken yet.
// Returns the first dict offset of this lap that may NOT be written (can be
// > FDictSize, meaning "no limit in this lap").
function TLZHAMStreamDecoder.WaitForSpace(lap_base: Cardinal; ofs: uint): Int64;
begin
  while True do
  begin
    // position p may be written iff p - consumed < dict_size
    Result := Int64(Int32(Cardinal(ALoad(FConsumed)) - lap_base)) + FDictSize;
    if Int64(ofs) < Result then Exit;

    AStore(FWorkerWaitingSpace, 1);
    Result := Int64(Int32(Cardinal(ALoad(FConsumed)) - lap_base)) + FDictSize;
    if Int64(ofs) < Result then
    begin
      AStore(FWorkerWaitingSpace, 0);
      Exit;
    end;
    FWorkerEvent.WaitFor(INFINITE);
    AStore(FWorkerWaitingSpace, 0);
    CheckAbort;
  end;
end;

// Worker: release the slab we were decoding from and take the next one.
// Returns False at end of input.
function TLZHAMStreamDecoder.TakeNextSlab(out p: puint8; out n: NativeUInt): Boolean;
begin
  p := nil; n := 0;
  FLock.Enter;
  try
    FInUse := False;   // the previous slab (just before FHead) is free again
    while FFilled = 0 do
    begin
      if FInputEOF then begin Result := False; Exit; end;
      FWorkerWaitingInput := True;
      FLock.Leave;
      try
        SignalCaller;                    // caller may be waiting for output
        FWorkerEvent.WaitFor(INFINITE);
      finally
        FLock.Enter;
      end;
      FWorkerWaitingInput := False;
      CheckAbort;
    end;
    p := FSlabs[FHead].Data;
    n := FSlabs[FHead].Len;
    FHead := (FHead + 1) mod cNumSlabs;
    Dec(FFilled);
    FInUse := True;
    Result := True;
  finally
    FLock.Leave;
  end;
end;

// The codec's need-bytes hook: hands the worker the next input slab.
procedure StreamNeedBytes(num_bytes_consumed: NativeUInt; pPrivate: Pointer;
  var pBuf: puint8; var buf_size: NativeUInt; var eof_flag: Boolean);
var
  d: TLZHAMStreamDecoder;
  p: puint8;
  n: NativeUInt;
begin
  d := TLZHAMStreamDecoder(pPrivate);
  if d.TakeNextSlab(p, n) then
  begin
    pBuf := p;
    buf_size := n;
    eof_flag := False;
  end
  else
  begin
    // End of input. Once the codec is told eof_flag = True it never calls
    // back again and silently decodes zero bits forever, so a truncated
    // stream would produce endless garbage (the old decoder did exactly
    // that). Instead hand it small zero pads: the few bytes it may
    // legitimately peek past the real end (greedy 64-bit refill) are
    // covered, and anything beyond that is reported as truncation.
    Inc(d.FPhantomReads);
    if d.FPhantomReads > 4 then
      raise Exception.Create('LZHAM: compressed stream is truncated');
    pBuf := @g_ZeroPad[0];
    buf_size := SizeOf(g_ZeroPad);
    eof_flag := False;
  end;
end;

// Caller: copy input into the slab queue. Returns bytes accepted.
function TLZHAMStreamDecoder.PushInput(pIn: puint8; in_size: NativeUInt;
  no_more_input: Boolean): NativeUInt;
var
  last, tail, used: Integer;
  n: NativeUInt;
  wake: Boolean;
begin
  Result := 0;
  wake := False;
  FLock.Enter;
  try
    while in_size > 0 do
    begin
      // Top up the last published slab if the worker has not taken it yet
      // (keeps slabs full when the caller feeds small buffers).
      if FFilled > 0 then
      begin
        last := (FHead + FFilled - 1) mod cNumSlabs;
        n := FSlabCap - FSlabs[last].Len;
        if n > 0 then
        begin
          if n > in_size then n := in_size;
          Move(pIn^, (FSlabs[last].Data + FSlabs[last].Len)^, n);
          Inc(FSlabs[last].Len, n);
          Inc(pIn, n); Dec(in_size, n); Inc(Result, n);
          Continue;
        end;
      end;
      used := FFilled;
      if FInUse then Inc(used);
      if used >= cNumSlabs then Break;          // queue full
      tail := (FHead + FFilled) mod cNumSlabs;
      n := FSlabCap;
      if n > in_size then n := in_size;
      Move(pIn^, FSlabs[tail].Data^, n);
      FSlabs[tail].Len := n;
      Inc(FFilled);
      Inc(pIn, n); Dec(in_size, n); Inc(Result, n);
      wake := True;
    end;
    if no_more_input and (in_size = 0) and not FInputEOF then
    begin
      FInputEOF := True;
      FEOFMarked := True;
      wake := True;
    end;
    if (wake or (Result > 0)) and FWorkerWaitingInput then
      FWorkerEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

// Caller: copy published output out of the ring.
function TLZHAMStreamDecoder.DrainOutput(pOut: puint8; out_cap: NativeUInt): NativeUInt;
var
  produced, consumed: Cardinal;
  avail, ofs, n: NativeUInt;
begin
  Result := 0;
  produced := Cardinal(ALoad(FProduced));
  consumed := Cardinal(FConsumed);
  avail := NativeUInt(Cardinal(produced - consumed));   // wrap-safe past 4 GB
  if avail = 0 then Exit;
  if avail > out_cap then avail := out_cap;

  while avail > 0 do
  begin
    ofs := consumed and FDictSizeMask;
    n := FDictSize - ofs;
    if n > avail then n := avail;
    Move(FDict[ofs], pOut^, n);
    if FParams.m_compute_adler32 then
      FComputedAdler32 := LZHAM_adler32(@FDict[ofs], n, FComputedAdler32);
    Inc(pOut, n);
    Inc(Result, n);
    Dec(avail, n);
    consumed := consumed + Cardinal(n);
  end;

  AStore(FConsumed, Integer(consumed));
  if ALoad(FWorkerWaitingSpace) <> 0 then FWorkerEvent.SetEvent;
end;

function TLZHAMStreamDecoder.Decompress(pIn: puint8; in_size: NativeUInt;
  out in_consumed: NativeUInt; pOut: puint8; out_cap: NativeUInt;
  out out_written: NativeUInt; no_more_input: Boolean): TLZHAMStreamStatus;
var
  n: NativeUInt;
  starving: Boolean;

  function WorkerDone: Boolean;
  begin
    Result := ALoad(FDone) <> 0;
  end;

  function OutputPending: Boolean;
  begin
    Result := ALoad(FProduced) <> FConsumed;
  end;

  function InputStarved: Boolean;
  begin
    FLock.Enter;
    try
      Result := (FFilled = 0) and not FInputEOF;
    finally
      FLock.Leave;
    end;
  end;

begin
  in_consumed := 0;
  out_written := 0;

  if FResultReported then begin Result := FFinalStatus; Exit; end;

  while True do
  begin
    // (Re)offer input: the queue may have had no room on the previous pass.
    if (in_consumed < in_size) or (no_more_input and not FEOFMarked) then
      Inc(in_consumed, PushInput(pIn + in_consumed, in_size - in_consumed, no_more_input));

    if out_written < out_cap then
    begin
      n := DrainOutput(pOut + out_written, out_cap - out_written);
      Inc(out_written, n);
      Inc(FTotalOut, n);
    end;

    if out_written >= out_cap then
    begin
      if (out_cap = 0) and WorkerDone and not OutputPending then
        // fall through to the completion check below
      else
      begin
        Result := LZHAM_STREAM_HAS_MORE_OUTPUT;
        Exit;
      end;
    end;

    if WorkerDone and not OutputPending then
    begin
      // Everything the worker produced has been handed out.
      if FFailed then
        Result := LZHAM_STREAM_FAILED
      else if FParams.m_compute_adler32 and (FFileAdler32 <> FComputedAdler32) then
      begin
        FFailed := True;
        FErrMsg := 'LZHAM: adler32 mismatch';
        Result := LZHAM_STREAM_FAILED;
      end
      else
        Result := LZHAM_STREAM_SUCCESS;
      FFinalStatus := Result;
      FResultReported := True;
      Exit;
    end;

    if out_written > 0 then
    begin
      Result := LZHAM_STREAM_NOT_FINISHED;
      Exit;
    end;

    starving := InputStarved;
    if starving and (in_consumed = in_size) then
    begin
      // Everything offered was taken and the worker wants more.
      Result := LZHAM_STREAM_NEEDS_MORE_INPUT;
      Exit;
    end;
    if in_consumed > 0 then
    begin
      Result := LZHAM_STREAM_NOT_FINISHED;
      Exit;
    end;

    // Nothing to hand out yet and nothing more we can do: sleep until the
    // worker publishes output, asks for input, or finishes.
    AStore(FCallerWaiting, 1);
    if (not OutputPending) and (not WorkerDone) and (not InputStarved) then
      FCallerEvent.WaitFor(INFINITE);
    AStore(FCallerWaiting, 0);
  end;
end;

// ---------------------------------------------------------------------------
// Worker: the decoder proper.
// ---------------------------------------------------------------------------
procedure TLZHAMStreamDecoder.WorkerBody;
var
  codec: Tsymbol_codec;
  base: TLZDecompBase;
  lit_table, delta_lit_table, main_table, dist_lsb_table: Tquasi_adaptive_huffman_data_model;
  rep_len_table: array[0..1] of Tquasi_adaptive_huffman_data_model;
  large_len_table: array[0..1] of Tquasi_adaptive_huffman_data_model;
  is_match_model, is_rep_model, is_rep0_model, is_rep0_single_byte_model,
    is_rep1_model, is_rep2_model: array[0..cNumStates-1] of Tadaptive_bit_model;

  dict_size_mask: uint;
  pDst, pDst_end: puint8;
  dst_ofs: uint;
  lap_base: Cardinal;          // total output position of dict offset 0 in this lap
  next_check: Int64;           // dict offset at which Checkpoint must run
  max_update_interval, update_interval_slow_rate, rate: uint;
  succeeded: Boolean;
  block_type, flush_tmp, n: uint;
  block_flush_type: uint;
  match_hist0, match_hist1, match_hist2, match_hist3: int32;
  cur_state, match_model_index, is_match_bit: uint;
  match_hist0_ofs, rep_lit0, r: uint;
  match_len: uint;
  is_rep, is_rep0, is_rep0_len1, is_rep1, is_rep2: uint;
  sym, match_slot, num_extra_bits, extra_bits, e, j, hk, hb: uint;
  temp: int32;
  src_ofs, hi_ofs: uint;
  pCopy_src, pCopy_dst: puint8;
  i: Integer;
  c: uint8;
  num_raw_bytes_remaining, num_raw_bytes_check_bits: uint;
  rb0, rb1, rb2: uint;
  bbyte: int32;
  lo16: uint;
  pIn0: puint8;
  nIn0, avail, lim: NativeUInt;

  procedure Fail(const msg: string);
  begin
    FFailed := True;
    if FErrMsg = '' then FErrMsg := msg;
  end;

  // Publish progress, then make sure dst_ofs may be written. Runs only when
  // dst_ofs reaches next_check, so the hot loops pay one compare per symbol.
  procedure Checkpoint;
  var allowed: Int64;
  begin
    CheckAbort;
    PublishProduced(Cardinal(lap_base + dst_ofs));
    allowed := WaitForSpace(lap_base, dst_ofs);
    next_check := Int64(dst_ofs) + cPublishBytes;
    if allowed < next_check then next_check := allowed;
  end;

  // The write cursor ran off the end of the window.
  procedure Wrap;
  begin
    lap_base := Cardinal(lap_base + FDictSize);
    dst_ofs := 0;
    Checkpoint;
  end;

  procedure ResetArith;
  var q: Integer;
  begin
    for q := 0 to cNumStates - 1 do
    begin
      is_match_model[q].clear; is_rep_model[q].clear; is_rep0_model[q].clear;
      is_rep0_single_byte_model[q].clear; is_rep1_model[q].clear; is_rep2_model[q].clear;
    end;
  end;

  procedure ResetHuff;
  begin
    lit_table.reset; delta_lit_table.reset; main_table.reset;
    rep_len_table[0].reset; rep_len_table[1].reset;
    large_len_table[0].reset; large_len_table[1].reset; dist_lsb_table.reset;
  end;

  procedure ResetUpdateRates;
  begin
    lit_table.reset_update_rate; delta_lit_table.reset_update_rate;
    main_table.reset_update_rate; rep_len_table[0].reset_update_rate;
    rep_len_table[1].reset_update_rate; large_len_table[0].reset_update_rate;
    large_len_table[1].reset_update_rate; dist_lsb_table.reset_update_rate;
  end;

  procedure FreeHuff;
  begin
    lit_table.clear; delta_lit_table.clear; main_table.clear;
    rep_len_table[0].clear; rep_len_table[1].clear;
    large_len_table[0].clear; large_len_table[1].clear; dist_lsb_table.clear;
  end;

label done_stream;
begin
  // The models are locals -> stack garbage. init2() FreeMem()s their pointer
  // fields, so they must be zeroed first.
  FillChar(lit_table,       SizeOf(lit_table),       0);
  FillChar(delta_lit_table, SizeOf(delta_lit_table), 0);
  FillChar(main_table,      SizeOf(main_table),      0);
  FillChar(dist_lsb_table,  SizeOf(dist_lsb_table),  0);
  FillChar(rep_len_table,   SizeOf(rep_len_table),   0);
  FillChar(large_len_table, SizeOf(large_len_table), 0);

  codec.reset;
  LZ_InitPositionSlots(base, FParams.m_dict_size_log2);

  dict_size_mask := FDictSizeMask;
  pDst     := FDict;
  pDst_end := pDst + FDictSize;
  dst_ofs  := FSeedLen and dict_size_mask;       // 0 unless seeded
  lap_base := Cardinal(FSeedLen - dst_ofs);
  next_check := Int64(dst_ofs) + cPublishBytes;
  if next_check > Int64(dst_ofs) + FDictSize then next_check := Int64(dst_ofs) + FDictSize;

  rate := FParams.m_table_update_rate;
  if rate = 0 then rate := LZHAM_DEFAULT_TABLE_UPDATE_RATE;
  if rate < 1 then rate := 1;
  if rate > LZHAM_FASTEST_TABLE_UPDATE_RATE then rate := LZHAM_FASTEST_TABLE_UPDATE_RATE;
  Dec(rate);
  max_update_interval       := g_table_update_settings[rate].m_max_update_interval;
  update_interval_slow_rate := g_table_update_settings[rate].m_slow_rate;

  try
    if not TakeNextSlab(pIn0, nIn0) or (nIn0 = 0) then
    begin
      Fail('LZHAM: no input');
      goto done_stream;
    end;

    if not codec.start_decoding(pIn0, nIn0, False, @StreamNeedBytes, Pointer(Self)) then
    begin
      Fail('LZHAM: start_decoding failed');
      goto done_stream;
    end;

    succeeded := lit_table.init2(False, 256, max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and delta_lit_table.init2(False, 256, max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and main_table.init2(False,
      cLZXNumSpecialLengths + (base.m_num_lzx_slots - cLZXLowestUsableMatchSlot) * 8,
      max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and rep_len_table[0].init2(False,
      cNumHugeMatchCodes + (cMaxMatchLen - cMinMatchLen + 1),
      max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and rep_len_table[1].init2(False,
      cNumHugeMatchCodes + (cMaxMatchLen - cMinMatchLen + 1),
      max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and large_len_table[0].init2(False,
      cNumHugeMatchCodes + cLZXNumSecondaryLengths,
      max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and large_len_table[1].init2(False,
      cNumHugeMatchCodes + cLZXNumSecondaryLengths,
      max_update_interval, update_interval_slow_rate, nil);
    succeeded := succeeded and dist_lsb_table.init2(False, 16,
      max_update_interval, update_interval_slow_rate, nil);
    if not succeeded then
    begin
      Fail('LZHAM: model init failed');
      goto done_stream;
    end;

    // The reference adaptive_bit_model ctor calls clear(); without this
    // m_bit_0_prob = 0 and every arithmetic bit decodes as 1.
    ResetArith;

    // ---- block loop ----
    while True do
    begin
      CheckAbort;

      block_type := codec.get_bits(cBlockHeaderBits);

      if block_type = cSyncBlock then
      begin
        flush_tmp := codec.get_bits(cBlockFlushTypeBits);
        if flush_tmp = 1 then ResetUpdateRates
        else if flush_tmp = 2 then begin ResetHuff; ResetArith; end;

        codec.decode_align_to_byte;
        n := codec.get_bits(16);
        if n <> 0 then begin Fail('LZHAM: bad sync block'); goto done_stream; end;
        n := codec.get_bits(16);
        if n <> $FFFF then begin Fail('LZHAM: bad sync block'); goto done_stream; end;

        // A sync block is an explicit flush point.
        Checkpoint;
      end

      else if block_type = cRawBlock then
      begin
        num_raw_bytes_remaining := codec.get_bits(24);
        num_raw_bytes_check_bits := codec.get_bits(8);
        rb0 := num_raw_bytes_remaining and $FF;
        rb1 := (num_raw_bytes_remaining shr 8) and $FF;
        rb2 := (num_raw_bytes_remaining shr 16) and $FF;
        if num_raw_bytes_check_bits <> ((rb0 xor rb1) xor rb2) then
        begin Fail('LZHAM: bad raw block'); goto done_stream; end;
        Inc(num_raw_bytes_remaining);
        codec.decode_align_to_byte;

        // Whole bytes still sitting in the bit buffer.
        while num_raw_bytes_remaining <> 0 do
        begin
          bbyte := codec.decode_remove_byte_from_bit_buf;
          if bbyte < 0 then Break;
          if Int64(dst_ofs) >= next_check then Checkpoint;
          pDst[dst_ofs] := uint8(bbyte);
          Inc(dst_ofs);
          if dst_ofs > dict_size_mask then Wrap;
          Dec(num_raw_bytes_remaining);
        end;

        // The bit buffer is empty now (byte aligned, all whole bytes taken),
        // so copy the rest straight from the input buffer in runs. get_bits(8)
        // is only used at an input-buffer boundary to pull in the next slab.
        while num_raw_bytes_remaining <> 0 do
        begin
          if Int64(dst_ofs) >= next_check then Checkpoint;
          avail := NativeUInt(codec.m_pDecode_buf_end - codec.m_pDecode_buf_next);
          if avail = 0 then
          begin
            pDst[dst_ofs] := uint8(codec.get_bits(8));
            Inc(dst_ofs);
            if dst_ofs > dict_size_mask then Wrap;
            Dec(num_raw_bytes_remaining);
            Continue;
          end;
          if avail > num_raw_bytes_remaining then avail := num_raw_bytes_remaining;
          lim := NativeUInt(next_check - Int64(dst_ofs));
          if avail > lim then avail := lim;
          lim := FDictSize - dst_ofs;
          if avail > lim then avail := lim;
          Move(codec.m_pDecode_buf_next^, pDst[dst_ofs], avail);
          Inc(codec.m_pDecode_buf_next, avail);
          Inc(dst_ofs, avail);
          Dec(num_raw_bytes_remaining, avail);
          if dst_ofs > dict_size_mask then Wrap;
        end;
      end

      else if block_type = cCompBlock then
      begin
        codec.start_arith_decoding;
        match_hist0 := 1; match_hist1 := 1; match_hist2 := 1; match_hist3 := 1;
        cur_state := 0;

        block_flush_type := codec.get_bits(cBlockFlushTypeBits);
        if block_flush_type = 1 then ResetUpdateRates
        else if block_flush_type = 2 then begin ResetHuff; ResetArith; end;

        while True do
        begin
          match_model_index := cur_state;
          is_match_bit := codec.decode_arith_bit(is_match_model[match_model_index]);

          if is_match_bit = 0 then
          begin
            // ---- literal ----
            if Int64(dst_ofs) >= next_check then Checkpoint;
            if cur_state < cNumLitStates then
            begin
              r := codec.decode_huff(lit_table);
              pDst[dst_ofs] := uint8(r);
            end
            else
            begin
              match_hist0_ofs := uint(int32(dst_ofs) - match_hist0);
              rep_lit0 := pDst[match_hist0_ofs and dict_size_mask];
              r := codec.decode_huff(delta_lit_table);
              r := r xor rep_lit0;
              pDst[dst_ofs] := uint8(r);
            end;
            cur_state := s_literal_next_state[cur_state];

            Inc(dst_ofs);
            if dst_ofs > dict_size_mask then Wrap;
          end
          else
          begin
            // ---- match ----
            match_len := 1;
            is_rep := codec.decode_arith_bit(is_rep_model[cur_state]);
            if is_rep <> 0 then
            begin
              is_rep0 := codec.decode_arith_bit(is_rep0_model[cur_state]);
              if is_rep0 <> 0 then
              begin
                is_rep0_len1 := codec.decode_arith_bit(is_rep0_single_byte_model[cur_state]);
                if is_rep0_len1 <> 0 then
                begin
                  if cur_state < cNumLitStates then cur_state := 9 else cur_state := 11;
                end
                else
                begin
                  match_len := codec.decode_huff(rep_len_table[Ord(cur_state >= cNumLitStates)]);
                  Inc(match_len, cMinMatchLen);
                  if match_len = (cMaxMatchLen + 1) then
                  begin
                    match_len := 0;
                    repeat hb := codec.get_bits(1); if hb = 0 then Break; Inc(match_len); until match_len >= 3;
                    hk := codec.get_bits(s_huge_match_code_len[match_len]);
                    match_len := s_huge_match_base_len[match_len] + hk;
                  end;
                  if cur_state < cNumLitStates then cur_state := 8 else cur_state := 11;
                end;
              end
              else
              begin
                match_len := codec.decode_huff(rep_len_table[Ord(cur_state >= cNumLitStates)]);
                Inc(match_len, cMinMatchLen);
                if match_len = (cMaxMatchLen + 1) then
                begin
                  match_len := 0;
                  repeat hb := codec.get_bits(1); if hb = 0 then Break; Inc(match_len); until match_len >= 3;
                  hk := codec.get_bits(s_huge_match_code_len[match_len]);
                  match_len := s_huge_match_base_len[match_len] + hk;
                end;
                is_rep1 := codec.decode_arith_bit(is_rep1_model[cur_state]);
                if is_rep1 <> 0 then
                begin
                  temp := match_hist1; match_hist1 := match_hist0; match_hist0 := temp;
                end
                else
                begin
                  is_rep2 := codec.decode_arith_bit(is_rep2_model[cur_state]);
                  if is_rep2 <> 0 then
                  begin
                    temp := match_hist2; match_hist2 := match_hist1; match_hist1 := match_hist0; match_hist0 := temp;
                  end
                  else
                  begin
                    temp := match_hist3; match_hist3 := match_hist2; match_hist2 := match_hist1; match_hist1 := match_hist0; match_hist0 := temp;
                  end;
                end;
                if cur_state < cNumLitStates then cur_state := 8 else cur_state := 11;
              end;
            end
            else
            begin
              sym := codec.decode_huff(main_table);
              sym := uint(int32(sym) - int32(cLZXNumSpecialLengths));
              if int32(sym) < 0 then
              begin
                if int32(sym) = (cLZXSpecialCodeEndOfBlockCode - int32(cLZXNumSpecialLengths)) then
                  Break
                else
                begin
                  match_hist0 := 1; match_hist1 := 1; match_hist2 := 1; match_hist3 := 1;
                  cur_state := 0;
                  Continue;
                end;
              end;
              match_len := (sym and 7) + 2;
              match_slot := (sym shr 3) + cLZXLowestUsableMatchSlot;
              if match_slot >= cLZXMaxPositionSlots then
              begin Fail('LZHAM: bad match slot'); goto done_stream; end;

              if match_len = 9 then
              begin
                e := codec.decode_huff(large_len_table[Ord(cur_state >= cNumLitStates)]);
                Inc(match_len, e);
                if match_len = (cMaxMatchLen + 1) then
                begin
                  match_len := 0;
                  repeat hb := codec.get_bits(1); if hb = 0 then Break; Inc(match_len); until match_len >= 3;
                  hk := codec.get_bits(s_huge_match_code_len[match_len]);
                  match_len := s_huge_match_base_len[match_len] + hk;
                end;
              end;

              num_extra_bits := g_lzx_position_extra_bits[match_slot];
              if num_extra_bits < 3 then
                extra_bits := codec.get_bits(num_extra_bits)
              else
              begin
                extra_bits := 0;
                if num_extra_bits > 4 then
                begin
                  extra_bits := codec.get_bits(num_extra_bits - 4);
                  extra_bits := extra_bits shl 4;
                end;
                j := codec.decode_huff(dist_lsb_table);
                Inc(extra_bits, j);
              end;
              match_hist3 := match_hist2; match_hist2 := match_hist1; match_hist1 := match_hist0;
              match_hist0 := int32(g_lzx_position_base[match_slot] + extra_bits);
              if cur_state < cNumLitStates then cur_state := cNumLitStates else cur_state := cNumLitStates + 3;
            end;

            // Corrupt-stream guard: a distance beyond the window or a
            // nonsensical length would otherwise index outside FDict.
            if (uint(match_hist0) = 0) or (uint(match_hist0) > FDictSize) or
               (match_len > uint(cMaxHugeMatchLen)) then
            begin Fail('LZHAM: bad match'); goto done_stream; end;

            // ---- copy match ----
            src_ofs := (dst_ofs - uint(match_hist0)) and dict_size_mask;
            pCopy_src := pDst + src_ofs;

            if src_ofs > dst_ofs then hi_ofs := src_ofs else hi_ofs := dst_ofs;

            if ((hi_ofs + match_len) > dict_size_mask) or
               ((Int64(dst_ofs) + match_len) > next_check) then
            begin
              // Wraps the window, or crosses a checkpoint: one byte at a time.
              repeat
                if Int64(dst_ofs) >= next_check then Checkpoint;
                pDst[dst_ofs] := pCopy_src^;
                Inc(dst_ofs);
                Inc(pCopy_src);
                if pCopy_src = pDst_end then pCopy_src := pDst;
                if dst_ofs > dict_size_mask then Wrap;
                Dec(match_len);
              until match_len = 0;
            end
            else
            begin
              pCopy_dst := pDst + dst_ofs;
              if match_hist0 = 1 then
              begin
                c := pCopy_src^;
                if match_len < 8 then
                  for i := match_len downto 1 do begin pCopy_dst^ := c; Inc(pCopy_dst); end
                else
                  FillChar(pCopy_dst^, match_len, c);
              end
              else
              begin
                if (match_len < 8) or (int32(match_len) > match_hist0) then
                  for i := match_len downto 1 do begin pCopy_dst^ := pCopy_src^; Inc(pCopy_dst); Inc(pCopy_src); end
                else
                  Move(pCopy_src^, pCopy_dst^, match_len);
              end;
              Inc(dst_ofs, match_len);
            end;
          end;
        end; // comp inner

        codec.decode_align_to_byte;
      end

      else if block_type = cEOFBlock then
        Break

      else
      begin
        Fail('LZHAM: bad block type'); goto done_stream;
      end;
    end;

    // trailer: adler32 (verified on the caller's side once it has every byte)
    codec.decode_align_to_byte;
    FFileAdler32 := codec.get_bits(16);
    lo16 := codec.get_bits(16);
    FFileAdler32 := (FFileAdler32 shl 16) or lo16;

  done_stream:
    codec.stop_decoding;

  finally
    // Hand over whatever is left in the window - also on failure/exception,
    // so the caller gets every byte decoded before the error.
    PublishProduced(Cardinal(lap_base + dst_ofs));
    // The models allocate with GetMem/New and are not auto-finalised.
    FreeHuff;
    codec.reset;
  end;
end;

end.
