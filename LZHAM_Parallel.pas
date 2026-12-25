unit LZHAM_Parallel;
{
  LZHAM_Parallel.pas  -- multi-core LZHAM compression

  WHY THE OLD CODE COULD NOT USE THE CPU
  ---------------------------------------
  LZHAM compression has two phases per 1 MB window: match finding and the
  optimal parse / coding. Only match finding was threaded (helper threads in
  LZHAM_MatchAccel). The parse is strictly sequential - every decision depends
  on the coder state left by the previous one - and it is at least half of
  the work at the higher levels. While it runs, all helper threads sit idle,
  so beyond ~2 threads adding more changed nothing (Amdahl's law), and the
  streaming compressor (TLZHAMStreamComp) ignored AThreads altogether.

  WHAT THIS UNIT DOES
  -------------------
  1. TLZHAMParallelStreamComp - one ordinary LZHAM stream, compressed in
     parallel chunks:

       * the input is cut into chunks (default 32 MB);
       * each chunk is compressed on its own core by its own compressor;
       * before compressing, that compressor is PRIMED with the bytes that
         precede the chunk (default up to 16 MB, never more than the
         dictionary). Priming only fills the match finder - nothing is coded -
         exactly like the reference's seed-dictionary feature. So a chunk can
         still use matches that reach back into the previous chunk, which is
         why the ratio stays within a fraction of a percent of a single-thread
         run;
       * chunks are joined with a 5-byte sync block of flush type 2 ("reset
         all tables"). Any LZHAM decoder handles that - including the old one
         and the reference C++ decoder - because the decoder's window still
         contains the previous chunk, and the table reset puts the decoder's
         models in the same state as the fresh compressor that coded the next
         chunk;
       * a single EOF block carries the Adler-32 of the whole input.

     The result is a normal LZHAM stream: same header, same decoder, no format
     change. Output is deterministic (same bytes every run, any thread count).

  2. LZHAM_CompressBlocksParallel - the legacy block format ([dict] then
     (usize, csize, data)*) already consists of independent streams, so the
     blocks are simply compressed concurrently and written in order. The
     output is byte-identical to the old serial writer.

  Memory: each running chunk job owns (prime + chunk) of input, its output,
  and a compressor whose match finder is sized to what the job can reach
  (m_window_log2): window + 8*window bytes of tree nodes + 64 MB hash. With
  the defaults and dict >= 25 that is roughly 450 MB per thread. Set
  LZHAMParallelMemoryBudgetMB to cap the number of concurrent jobs.

  Target: Delphi / FPC 3.2.2.
}

{$IFDEF FPC}{$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}{$H+}{$ENDIF}
{$Q-}{$R-}{$POINTERMATH ON}

interface

uses
  SysUtils, Classes, SyncObjs,
  LZHAM_Types, LZHAM_Checksum, LZHAM_Comp, LZHAM_StreamDecomp;

type
  // Codes pData as a run of LZHAM blocks (NO EOF block), after priming the
  // match finder with pPrime (history only, not emitted).
  TLZHAMChunkCompressFunc = function(const params: TLZHAMCompParams;
    pPrime: puint8; primeLen: NativeUInt; pData: puint8; dataLen: NativeUInt;
    var outBuf: TBytes; out outLen: NativeUInt; out errMsg: string): Boolean;

  // Codes pData as a COMPLETE, independent LZHAM stream (with EOF block).
  TLZHAMBufferCompressFunc = function(const params: TLZHAMCompParams;
    pData: puint8; dataLen: NativeUInt;
    var outBuf: TBytes; out outLen: NativeUInt; out errMsg: string): Boolean;

var
  // Hooks (the defaults call the real compressor; tests may swap them).
  LZHAMChunkCompressor: TLZHAMChunkCompressFunc = nil;
  LZHAMBufferCompressor: TLZHAMBufferCompressFunc = nil;

  // Caps the number of concurrent jobs so the estimated memory stays under
  // this many MB (0 = no cap, only the thread count limits concurrency).
  // Rough per-job cost: 9 x dictionary (capped by what the job can reach)
  // + 64 MB + 2 x (prime + chunk). dict 25 ~ 0.45 GB, dict 26 ~ 0.75 GB,
  // dict 27 ~ 1.3 GB per concurrent job.
  LZHAMParallelMemoryBudgetMB: Integer = 6144;

  // Decode every compressed chunk (against its primed history) on the same
  // worker right after compressing it, and fail loudly on any mismatch. LZHAM
  // decodes ~100x faster than it compresses at levels 3-4, so this costs a
  // few percent and guarantees the archive you write can be read back.
  LZHAMParallelVerify: Boolean = True;

const
  cLZHAMDefaultChunkSize = 32 * 1024 * 1024;
  cLZHAMDefaultPrimeSize = 16 * 1024 * 1024;

type
  TLZHAMJob = class;

  // Small persistent thread pool with an ordered-completion signal.
  TLZHAMJobPool = class
  private
    FThreads: array of TThread;
    FLock: TCriticalSection;
    FQueue: TList;             // pending TLZHAMJob, FIFO
    FWork: TEvent;             // manual-reset: queue non-empty or quitting
    FDoneEvt: TEvent;          // auto-reset: some job finished
    FQuit: Boolean;
    function Take: TLZHAMJob;
  public
    constructor Create(ACount: Integer);
    destructor Destroy; override;
    procedure Submit(Job: TLZHAMJob);
    procedure WaitAnyDone(TimeoutMs: Cardinal);
  end;

  TLZHAMJob = class
  public
    Done: Integer;             // set (atomically) when finished
    OK: Boolean;
    ErrMsg: string;
    procedure Run; virtual; abstract;
  end;

  // -------------------------------------------------------------------------
  // Parallel single-stream compressor. Writes the raw LZHAM stream (no
  // header) to AOutput; the caller writes any header first.
  // -------------------------------------------------------------------------
  TLZHAMParallelStreamComp = class
  private
    FOutput: TStream;
    FParams: TLZHAMCompParams;
    FThreads: Integer;
    FChunk, FPrime: NativeUInt;
    FMaxInFlight: Integer;
    FPool: TLZHAMJobPool;
    FPending: TList;           // dispatched, not yet written, in order
    FCur: TBytes;              // [prime | data] being filled
    FCurPrime, FCurFill: NativeUInt;
    FNextIndex: Integer;
    FAdler: uint32;
    FTotalIn, FTotalOut: Int64;
    FFinished: Boolean;
    procedure Dispatch;
    procedure DrainCompleted(WaitForAll: Boolean);
    procedure WriteOut(const Buf; Len: NativeUInt);
  public
    // AChunkSize/APrimeSize = 0 -> defaults (clamped to the dictionary).
    constructor Create(AOutput: TStream; const AParams: TLZHAMCompParams;
      AThreads: Integer; AChunkSize: NativeUInt = 0; APrimeSize: NativeUInt = 0);
    destructor Destroy; override;
    procedure Write(pData: puint8; Len: NativeUInt);
    procedure Finish;
    property TotalIn: Int64 read FTotalIn;
    property TotalOut: Int64 read FTotalOut;
  end;

// Legacy block format writer ([dict] + (usize, csize, data)*), blocks
// compressed concurrently, output identical to the serial version.
// Progress: OnBlock(totalIn, totalOut, Ctx) after each block is written.
type
  TLZHAMProgressProc = procedure(TotalIn, TotalOut: Int64; Ctx: Pointer);

procedure LZHAM_CompressBlocksParallel(Input, Output: TStream;
  const Params: TLZHAMCompParams; BlockSize: NativeUInt; Threads: Integer;
  OnBlock: TLZHAMProgressProc = nil; Ctx: Pointer = nil);

// Rough per-job memory estimate in bytes (for budgeting / diagnostics).
function LZHAM_ChunkJobMemory(const Params: TLZHAMCompParams;
  InputBytes: NativeUInt): Int64;

// Chooses m_window_log2 for a job that primes `prime` bytes and codes `data`.
function LZHAM_WindowLog2For(DictLog2: uint; Prime, Data: NativeUInt): uint;

implementation

// ---------------------------------------------------------------------------
// 5-byte sync block, flush type 2 (reset Huffman + arithmetic models):
//   bits 00 (cSyncBlock) 10 (flush type 2) 0000 (align) | 0000 | FFFF
// EOF block: bits 11 (cEOFBlock) 000000 (align) | adler32 big-endian.
// Both verified against the reference C++ decoder.
// ---------------------------------------------------------------------------
const
  cSyncResetBlock: array[0..4] of Byte = ($20, $00, $00, $FF, $FF);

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

function MinNU(a, b: NativeUInt): NativeUInt; inline;
begin if a < b then Result := a else Result := b; end;

function CeilLog2(v: NativeUInt): uint;
begin
  Result := 0;
  while (NativeUInt(1) shl Result) < v do Inc(Result);
end;

function LZHAM_WindowLog2For(DictLog2: uint; Prime, Data: NativeUInt): uint;
begin
  // prime + data + one match-finder window of slack, rounded up to a power of 2
  Result := CeilLog2(Prime + MinNU(Data, 64 * 1024 * 1024) + 1024 * 1024);
  if Result > DictLog2 then Result := DictLog2;
  if Result < cMinDictSizeLog2 then Result := cMinDictSizeLog2;
end;

function LZHAM_ChunkJobMemory(const Params: TLZHAMCompParams;
  InputBytes: NativeUInt): Int64;
var w: uint;
begin
  w := Params.m_window_log2;
  if (w = 0) or (w > Params.m_dict_size_log2) then w := Params.m_dict_size_log2;
  Result := Int64(9) * (Int64(1) shl w)          // window + 8 bytes/pos of tree nodes
          + 64 * 1024 * 1024                      // 24-bit hash
          + Int64(InputBytes) * 2                 // input copy + output
          + 16 * 1024 * 1024;                     // parse graph, codec buffers, slack
end;

// ---------------------------------------------------------------------------
// Default compress functions (the real compressor)
// ---------------------------------------------------------------------------
function DefaultChunkCompress(const params: TLZHAMCompParams;
  pPrime: puint8; primeLen: NativeUInt; pData: puint8; dataLen: NativeUInt;
  var outBuf: TBytes; out outLen: NativeUInt; out errMsg: string): Boolean;
var
  bc: TLZHAMBlockCompressor;
  ofs, n, bs: NativeUInt;
begin
  Result := False;
  outLen := 0;
  errMsg := '';
  bc := TLZHAMBlockCompressor.Create;
  try
    if not bc.Init(params) then begin errMsg := 'LZHAM: compressor init failed'; Exit; end;
    if not bc.PrimeHistory(pPrime, primeLen) then begin errMsg := 'LZHAM: priming failed'; Exit; end;
    bs := bc.BlockSize;
    ofs := 0;
    while ofs < dataLen do
    begin
      n := MinNU(dataLen - ofs, bs);
      if not bc.CompressBlock(pData + ofs, uint(n)) then
      begin errMsg := 'LZHAM: block compress failed'; Exit; end;
      Inc(ofs, n);
    end;
    outLen := bc.OutputLen;
    SetLength(outBuf, outLen);
    if outLen > 0 then Move(bc.OutputPtr^, outBuf[0], outLen);
    Result := True;
  finally
    bc.Free;
  end;
end;

function DefaultBufferCompress(const params: TLZHAMCompParams;
  pData: puint8; dataLen: NativeUInt;
  var outBuf: TBytes; out outLen: NativeUInt; out errMsg: string): Boolean;
begin
  errMsg := '';
  Result := LZHAM_CompressMemory(params, pData, dataLen, outBuf, outLen);
  if not Result then errMsg := 'LZHAM: compression failed';
end;

// ---------------------------------------------------------------------------
// Job pool
// ---------------------------------------------------------------------------
type
  TLZHAMPoolThread = class(TThread)
  private
    FPool: TLZHAMJobPool;
  protected
    procedure Execute; override;
  public
    constructor Create(APool: TLZHAMJobPool);
  end;

constructor TLZHAMPoolThread.Create(APool: TLZHAMJobPool);
begin
  FPool := APool;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TLZHAMPoolThread.Execute;
var job: TLZHAMJob;
begin
  while True do
  begin
    job := FPool.Take;
    if job = nil then Exit;
    try
      job.Run;
    except
      on E: Exception do
      begin
        job.OK := False;
        job.ErrMsg := E.ClassName + ': ' + E.Message;
      end;
    end;
    AStore(job.Done, 1);
    FPool.FDoneEvt.SetEvent;
  end;
end;

constructor TLZHAMJobPool.Create(ACount: Integer);
var i: Integer;
begin
  inherited Create;
  if ACount < 1 then ACount := 1;
  FLock := TCriticalSection.Create;
  FQueue := TList.Create;
  FWork := TEvent.Create(nil, True, False, '');
  FDoneEvt := TEvent.Create(nil, False, False, '');
  SetLength(FThreads, ACount);
  for i := 0 to ACount - 1 do
    FThreads[i] := TLZHAMPoolThread.Create(Self);
end;

destructor TLZHAMJobPool.Destroy;
var i: Integer;
begin
  FLock.Enter;
  try
    FQuit := True;
    FWork.SetEvent;
  finally
    FLock.Leave;
  end;
  for i := 0 to Length(FThreads) - 1 do
  begin
    FThreads[i].WaitFor;
    FThreads[i].Free;
  end;
  FQueue.Free;
  FWork.Free;
  FDoneEvt.Free;
  FLock.Free;
  inherited Destroy;
end;

function TLZHAMJobPool.Take: TLZHAMJob;
begin
  while True do
  begin
    FLock.Enter;
    try
      if FQuit then begin Result := nil; Exit; end;
      if FQueue.Count > 0 then
      begin
        Result := TLZHAMJob(FQueue[0]);
        FQueue.Delete(0);
        if FQueue.Count = 0 then FWork.ResetEvent;
        Exit;
      end;
    finally
      FLock.Leave;
    end;
    FWork.WaitFor(INFINITE);
  end;
end;

procedure TLZHAMJobPool.Submit(Job: TLZHAMJob);
begin
  FLock.Enter;
  try
    FQueue.Add(Job);
    FWork.SetEvent;
  finally
    FLock.Leave;
  end;
end;

procedure TLZHAMJobPool.WaitAnyDone(TimeoutMs: Cardinal);
begin
  FDoneEvt.WaitFor(TimeoutMs);
end;

// ---------------------------------------------------------------------------
// Chunk job (stream format)
// ---------------------------------------------------------------------------
type
  TLZHAMChunkJob = class(TLZHAMJob)
  public
    Params: TLZHAMCompParams;
    Index: Integer;            // chunk number, 0-based
    Data: TBytes;              // [prime | chunk]
    PrimeLen, DataLen: NativeUInt;
    Output: TBytes;
    OutLen: NativeUInt;
    procedure Run; override;
  end;

// Decode a chunk's blocks + a synthetic EOF block with a decoder whose window
// is seeded with the prime, and compare with the original bytes.
function VerifyChunk(const params: TLZHAMCompParams; pPrime: puint8;
  primeLen: NativeUInt; pData: puint8; dataLen: NativeUInt;
  const comp: TBytes; compLen: NativeUInt; out errMsg: string): Boolean;
var
  dp: TLZHAMStreamDecompParams;
  dcd: TLZHAMStreamDecoder;
  eofb: array[0..4] of Byte;
  outb: array of Byte;
  stage: Integer;
  pIn: puint8;
  inLeft, used, got, checked: NativeUInt;
  st: TLZHAMStreamStatus;
  a: uint32;
begin
  Result := False;
  errMsg := '';
  a := LZHAM_adler32(pData, dataLen, cInitAdler32);
  eofb[0] := $C0; eofb[1] := Byte(a shr 24); eofb[2] := Byte(a shr 16);
  eofb[3] := Byte(a shr 8); eofb[4] := Byte(a);

  FillChar(dp, SizeOf(dp), 0);
  dp.m_dict_size_log2 := params.m_dict_size_log2;
  dp.m_table_update_rate := params.m_table_update_rate;
  dp.m_compute_adler32 := True;
  SetLength(outb, 256 * 1024);
  dcd := TLZHAMStreamDecoder.Create(dp, pPrime, primeLen);
  try
    stage := 0;
    if compLen > 0 then begin pIn := @comp[0]; inLeft := compLen; end
    else begin stage := 1; pIn := @eofb[0]; inLeft := 5; end;
    checked := 0;
    repeat
      st := dcd.Decompress(pIn, inLeft, used, @outb[0], Length(outb), got, stage = 1);
      Inc(pIn, used); Dec(inLeft, used);
      if (inLeft = 0) and (stage = 0) then
      begin
        stage := 1; pIn := @eofb[0]; inLeft := 5;
      end;
      if got > 0 then
      begin
        if (checked + got > dataLen) or
           not CompareMem(@outb[0], pData + checked, got) then
        begin
          errMsg := Format('LZHAM: parallel chunk self-check failed near byte %d', [checked]);
          Exit;
        end;
        Inc(checked, got);
      end;
      if st = LZHAM_STREAM_FAILED then
      begin
        errMsg := 'LZHAM: parallel chunk self-check failed: ' + dcd.ErrorMessage;
        Exit;
      end;
    until st = LZHAM_STREAM_SUCCESS;
    if checked <> dataLen then
    begin
      errMsg := Format('LZHAM: parallel chunk self-check: decoded %d of %d bytes', [checked, dataLen]);
      Exit;
    end;
    Result := True;
  finally
    dcd.Free;
  end;
end;

procedure TLZHAMChunkJob.Run;
var
  fn: TLZHAMChunkCompressFunc;
  pPrime: puint8;
begin
  fn := LZHAMChunkCompressor;
  if not Assigned(fn) then fn := @DefaultChunkCompress;
  if PrimeLen > 0 then pPrime := @Data[0] else pPrime := nil;
  OK := fn(Params, pPrime, PrimeLen, @Data[PrimeLen], DataLen, Output, OutLen, ErrMsg);
  if OK and LZHAMParallelVerify then
    OK := VerifyChunk(Params, pPrime, PrimeLen, @Data[PrimeLen], DataLen,
      Output, OutLen, ErrMsg);
  SetLength(Data, 0);          // input no longer needed; free it early
end;

// ---------------------------------------------------------------------------
// TLZHAMParallelStreamComp
// ---------------------------------------------------------------------------
constructor TLZHAMParallelStreamComp.Create(AOutput: TStream;
  const AParams: TLZHAMCompParams; AThreads: Integer; AChunkSize, APrimeSize: NativeUInt);
var
  dict: NativeUInt;
  jobs: Integer;
  per: Int64;
begin
  inherited Create;
  FOutput := AOutput;
  FParams := AParams;
  if AThreads < 1 then AThreads := 1;
  FThreads := AThreads;

  dict := NativeUInt(1) shl AParams.m_dict_size_log2;

  FPrime := APrimeSize;
  if FPrime = 0 then FPrime := cLZHAMDefaultPrimeSize;
  // History further back than the dictionary can never be referenced.
  if FPrime > dict - MinNU(dict div 2, 1024 * 1024) then
    FPrime := dict - MinNU(dict div 2, 1024 * 1024);

  FChunk := AChunkSize;
  if FChunk = 0 then
  begin
    FChunk := cLZHAMDefaultChunkSize;
    if FChunk < 2 * FPrime then FChunk := 2 * FPrime;
  end;
  if FChunk < 64 * 1024 then FChunk := 64 * 1024;

  // Each job gets 1 match-finder thread (the parallelism is across chunks)
  // and a match-finder window sized to what it can actually reach.
  FParams.m_max_helper_threads := 1;
  FParams.m_window_log2 := LZHAM_WindowLog2For(AParams.m_dict_size_log2, FPrime, FChunk);

  jobs := FThreads;
  if LZHAMParallelMemoryBudgetMB > 0 then
  begin
    per := LZHAM_ChunkJobMemory(FParams, FPrime + FChunk);
    jobs := Integer((Int64(LZHAMParallelMemoryBudgetMB) * 1024 * 1024) div per);
    if jobs < 1 then jobs := 1;
    if jobs > FThreads then jobs := FThreads;
  end;
  // one extra job queued so no worker idles between chunks
  FMaxInFlight := jobs + 1;

  FPool := TLZHAMJobPool.Create(jobs);
  FPending := TList.Create;
  SetLength(FCur, FChunk);
  FCurPrime := 0;
  FCurFill := 0;
  FAdler := cInitAdler32;
end;

destructor TLZHAMParallelStreamComp.Destroy;
var i: Integer;
begin
  // Not finished (exception path): stop the pool, discard pending work.
  FPool.Free;
  for i := 0 to FPending.Count - 1 do
    TObject(FPending[i]).Free;
  FPending.Free;
  inherited Destroy;
end;

procedure TLZHAMParallelStreamComp.WriteOut(const Buf; Len: NativeUInt);
begin
  if Len = 0 then Exit;
  FOutput.WriteBuffer(Buf, Len);
  Inc(FTotalOut, Len);
end;

// Write finished jobs to the output strictly in order.
procedure TLZHAMParallelStreamComp.DrainCompleted(WaitForAll: Boolean);
var
  job: TLZHAMChunkJob;
begin
  while FPending.Count > 0 do
  begin
    job := TLZHAMChunkJob(FPending[0]);
    if ALoad(job.Done) = 0 then
    begin
      if not WaitForAll then Exit;
      FPool.WaitAnyDone(50);
      Continue;
    end;
    FPending.Delete(0);
    try
      if not job.OK then
        raise Exception.Create('LZHAM parallel compress: ' + job.ErrMsg);
      // every chunk after the first starts with a table-reset sync block
      if job.Index > 0 then WriteOut(cSyncResetBlock, SizeOf(cSyncResetBlock));
      if job.OutLen > 0 then WriteOut(job.Output[0], job.OutLen);
    finally
      job.Free;
    end;
  end;
end;

procedure TLZHAMParallelStreamComp.Dispatch;
var
  job: TLZHAMChunkJob;
  nextPrime, total: NativeUInt;
  newBuf: TBytes;
begin
  // Back-pressure: keep at most FMaxInFlight chunks alive.
  while FPending.Count >= FMaxInFlight do
  begin
    DrainCompleted(False);
    if FPending.Count >= FMaxInFlight then FPool.WaitAnyDone(50);
  end;

  total := FCurPrime + FCurFill;

  job := TLZHAMChunkJob.Create;
  job.Params := FParams;
  job.Index := FNextIndex;
  job.PrimeLen := FCurPrime;
  job.DataLen := FCurFill;

  // Next chunk's history = the last FPrime bytes seen so far.
  nextPrime := MinNU(FPrime, total);
  SetLength(newBuf, nextPrime + FChunk);
  if nextPrime > 0 then
    Move(FCur[total - nextPrime], newBuf[0], nextPrime);

  job.Data := FCur;            // hand the filled buffer to the job (no copy)
  FCur := newBuf;
  FCurPrime := nextPrime;
  FCurFill := 0;

  Inc(FNextIndex);
  FPending.Add(job);
  FPool.Submit(job);

  DrainCompleted(False);
end;

procedure TLZHAMParallelStreamComp.Write(pData: puint8; Len: NativeUInt);
var n: NativeUInt;
begin
  if FFinished then raise Exception.Create('LZHAM: write after Finish');
  if Len = 0 then Exit;
  FAdler := LZHAM_adler32(pData, Len, FAdler);
  Inc(FTotalIn, Len);
  while Len > 0 do
  begin
    n := MinNU(Len, FChunk - FCurFill);
    Move(pData^, FCur[FCurPrime + FCurFill], n);
    Inc(FCurFill, n);
    Inc(pData, n);
    Dec(Len, n);
    if FCurFill = FChunk then Dispatch;
  end;
end;

procedure TLZHAMParallelStreamComp.Finish;
var
  eofb: array[0..4] of Byte;
begin
  if FFinished then Exit;
  FFinished := True;

  if FCurFill > 0 then
  begin
    // A stream that fits in a single chunk gets all the threads for its
    // match finder instead (nothing else could run in parallel anyway).
    if (FNextIndex = 0) and (FThreads > 1) then
    begin
      FParams.m_max_helper_threads := FThreads;
      FParams.m_window_log2 := 0;   // full dictionary, like the serial path
    end;
    Dispatch;
  end;

  DrainCompleted(True);

  eofb[0] := $C0;
  eofb[1] := Byte(FAdler shr 24);
  eofb[2] := Byte(FAdler shr 16);
  eofb[3] := Byte(FAdler shr 8);
  eofb[4] := Byte(FAdler);
  WriteOut(eofb, 5);
end;

// ---------------------------------------------------------------------------
// Legacy block format, parallel
// ---------------------------------------------------------------------------
type
  TLZHAMBlockJob = class(TLZHAMJob)
  public
    Params: TLZHAMCompParams;
    Data: TBytes;
    DataLen: NativeUInt;
    Output: TBytes;
    OutLen: NativeUInt;
    procedure Run; override;
  end;

procedure TLZHAMBlockJob.Run;
var fn: TLZHAMBufferCompressFunc;
begin
  fn := LZHAMBufferCompressor;
  if not Assigned(fn) then fn := @DefaultBufferCompress;
  OK := fn(Params, @Data[0], DataLen, Output, OutLen, ErrMsg);
  SetLength(Data, 0);
end;

function ReadFull(S: TStream; var Buf; Count: NativeUInt): NativeUInt;
var
  p: PByte;
  n: Longint;
begin
  Result := 0;
  p := @Buf;
  while Result < Count do
  begin
    n := S.Read(p^, Longint(MinNU(Count - Result, $40000000)));
    if n <= 0 then Break;
    Inc(p, n);
    Inc(Result, NativeUInt(n));
  end;
end;

procedure LZHAM_CompressBlocksParallel(Input, Output: TStream;
  const Params: TLZHAMCompParams; BlockSize: NativeUInt; Threads: Integer;
  OnBlock: TLZHAMProgressProc; Ctx: Pointer);
var
  pool: TLZHAMJobPool;
  pending: TList;
  job: TLZHAMBlockJob;
  jobs, maxInFlight: Integer;
  per: Int64;
  p: TLZHAMCompParams;
  eof: Boolean;
  buf: TBytes;
  got: NativeUInt;
  totalIn, totalOut: Int64;
  usize, csize: Cardinal;
  dictHdr: Cardinal;

  procedure DrainBlocks(WaitAll: Boolean);
  begin
    while pending.Count > 0 do
    begin
      job := TLZHAMBlockJob(pending[0]);
      if ALoad(job.Done) = 0 then
      begin
        if not WaitAll then Exit;
        pool.WaitAnyDone(50);
        Continue;
      end;
      pending.Delete(0);
      try
        if not job.OK then
          raise Exception.Create('LZHAM parallel compress: ' + job.ErrMsg);
        usize := Cardinal(job.DataLen);
        csize := Cardinal(job.OutLen);
        Output.WriteBuffer(usize, SizeOf(usize));
        Output.WriteBuffer(csize, SizeOf(csize));
        if csize > 0 then Output.WriteBuffer(job.Output[0], csize);
        Inc(totalIn, usize);
        Inc(totalOut, csize + 8);
        if Assigned(OnBlock) then OnBlock(totalIn, totalOut, Ctx);
      finally
        job.Free;
      end;
    end;
  end;

begin
  if Threads < 1 then Threads := 1;
  p := Params;
  p.m_max_helper_threads := 1;   // one core per block
  jobs := Threads;
  if LZHAMParallelMemoryBudgetMB > 0 then
  begin
    per := LZHAM_ChunkJobMemory(p, BlockSize);
    jobs := Integer((Int64(LZHAMParallelMemoryBudgetMB) * 1024 * 1024) div per);
    if jobs < 1 then jobs := 1;
    if jobs > Threads then jobs := Threads;
  end;
  maxInFlight := jobs + 1;

  dictHdr := Params.m_dict_size_log2;
  Output.WriteBuffer(dictHdr, SizeOf(dictHdr));
  totalIn := 0; totalOut := 4;

  pool := TLZHAMJobPool.Create(jobs);
  pending := TList.Create;
  try
    eof := False;
    while not eof do
    begin
      while pending.Count >= maxInFlight do
      begin
        DrainBlocks(False);
        if pending.Count >= maxInFlight then pool.WaitAnyDone(50);
      end;
      SetLength(buf, BlockSize);
      got := ReadFull(Input, buf[0], BlockSize);
      if got = 0 then Break;
      if got < BlockSize then eof := True;
      job := TLZHAMBlockJob.Create;
      job.Params := p;
      job.Data := buf;
      buf := nil;
      job.DataLen := got;
      pending.Add(job);
      pool.Submit(job);
      DrainBlocks(False);
    end;
    DrainBlocks(True);
  finally
    pool.Free;                 // joins the workers
    while pending.Count > 0 do
    begin
      TObject(pending[0]).Free;
      pending.Delete(0);
    end;
    pending.Free;
  end;
end;

end.
