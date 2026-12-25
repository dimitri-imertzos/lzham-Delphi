unit LZHAM_StreamComp;
{
  LZHAM_StreamComp.pas  -- FIXED

  TRUE INCREMENTAL streaming compressor for the native LZHAM port, matching the
  reference lzham_compress() call/return contract:

     status := enc.Compress(pIn, in_size, in_consumed,
                            pOut, out_cap, out_written, no_more_input);

  returning NEEDS_MORE_INPUT / HAS_MORE_OUTPUT / SUCCESS, resuming where it left
  off, without buffering the whole file.

  How it works (stackful coroutine, same pattern as LZHAM_StreamDecomp):
    A worker thread runs the linear LZHAM_Comp block loop. It accumulates input
    into a block-sized staging buffer; when the buffer fills (or at EOF), it
    compresses that block and emits the produced bytes to the caller's output
    buffer, yielding HAS_MORE_OUTPUT whenever the caller's buffer is full and
    NEEDS_MORE_INPUT whenever it needs more input to complete a block.

  Output is byte-identical to LZHAM_CompressMemory for the same input and
  params - streaming only changes WHEN bytes are handed back, not their value.

  Changes from the previous version:
    * FBlockSize is now clamped to the same limit LZHAM_Comp applies internally
      (dict_size div 8). It used to take params.m_block_size verbatim, so a
      caller passing the old 256 MB block size allocated a 256 MB staging
      buffer plus a ~288 MB codec output buffer per block.
    * A worker-thread exception no longer strands the caller on FYield forever.
    * EmitBytes / PullInput both honour termination, so Destroy cannot deadlock
      against a worker parked mid-yield.

  NOTE: the native compressor is single-threaded; AThreads is ignored.

  Requires Windows/Unix threads (Classes/SyncObjs). Target: Delphi / FPC 3.2.2.
}

{$IFDEF FPC}{$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}{$ENDIF}
{$Q-}{$R-}{$POINTERMATH ON}

interface

uses
  SysUtils, Classes, SyncObjs,
  LZHAM_Types, LZHAM_Comp;

type
  TLZHAMStreamCompStatus = (
    LZHAM_CSTREAM_NOT_FINISHED,
    LZHAM_CSTREAM_HAS_MORE_OUTPUT,
    LZHAM_CSTREAM_NEEDS_MORE_INPUT,
    LZHAM_CSTREAM_SUCCESS,
    LZHAM_CSTREAM_FAILED
  );

  TLZHAMStreamComp = class
  private
    FParams: TLZHAMCompParams;

    // caller I/O for the current Compress() call
    FpIn: puint8;
    FInSize: NativeUInt;
    FInConsumed: NativeUInt;
    FNoMoreInput: Boolean;

    FpOut: puint8;
    FOutCap: NativeUInt;
    FOutWritten: NativeUInt;

    // block staging
    FBlock: array of uint8;
    FBlockSize: uint;
    FBlockFilled: uint;

    // worker/coroutine machinery
    FWorker: TThread;
    FResume: TEvent;
    FYield: TEvent;
    FYieldStatus: TLZHAMStreamCompStatus;
    FFinished: Boolean;
    FFailed: Boolean;
    FErrMsg: string;
    FAborting: Boolean;

    procedure WorkerBody;
    procedure YieldToCaller(st: TLZHAMStreamCompStatus);
    procedure FinalYield(st: TLZHAMStreamCompStatus);
    function  PullInput: Boolean;
    procedure EmitBytes(pSrc: puint8; n: NativeUInt);
    function  Aborted: Boolean;
  public
    constructor Create(const params: TLZHAMCompParams);
    destructor Destroy; override;

    function Compress(pIn: puint8; in_size: NativeUInt; out in_consumed: NativeUInt;
      pOut: puint8; out_cap: NativeUInt; out out_written: NativeUInt;
      no_more_input: Boolean): TLZHAMStreamCompStatus;

    property ErrorMessage: string read FErrMsg;
  end;

implementation

type
  TLZHAMCompWorkerThread = class(TThread)
  private
    FEnc: TLZHAMStreamComp;
  protected
    procedure Execute; override;
  public
    constructor Create(enc: TLZHAMStreamComp);
  end;

constructor TLZHAMCompWorkerThread.Create(enc: TLZHAMStreamComp);
begin
  FEnc := enc;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TLZHAMCompWorkerThread.Execute;
begin
  FEnc.FResume.WaitFor(INFINITE);
  if Terminated then
  begin
    FEnc.FYieldStatus := LZHAM_CSTREAM_FAILED;
    FEnc.FFinished := True;
    FEnc.FYield.SetEvent;
    Exit;
  end;

  try
    FEnc.WorkerBody;
  except
    on E: Exception do
    begin
      FEnc.FFailed := True;
      FEnc.FFinished := True;
      FEnc.FErrMsg := E.ClassName + ': ' + E.Message;
      FEnc.FYieldStatus := LZHAM_CSTREAM_FAILED;
      FEnc.FYield.SetEvent;
    end;
  end;
end;

constructor TLZHAMStreamComp.Create(const params: TLZHAMCompParams);
var
  dict_size, max_block_size: uint;
begin
  inherited Create;
  FParams := params;

  if (params.m_dict_size_log2 < cMinDictSizeLog2) or
     (params.m_dict_size_log2 > cMaxDictSizeLog2) then
    raise Exception.CreateFmt('LZHAM: invalid dict_size_log2 %d (must be %d..%d)',
      [params.m_dict_size_log2, cMinDictSizeLog2, cMaxDictSizeLog2]);

  // Clamp exactly as LZHAM_Comp.init does, so the staging buffer matches what
  // the compressor will actually accept.
  dict_size := uint32(1) shl params.m_dict_size_log2;
  max_block_size := dict_size div 8;

  FBlockSize := params.m_block_size;
  if FBlockSize = 0 then FBlockSize := 512 * 1024;
  if FBlockSize > max_block_size then FBlockSize := max_block_size;
  if FBlockSize = 0 then FBlockSize := 1024;
  FParams.m_block_size := FBlockSize;

  SetLength(FBlock, FBlockSize);
  FBlockFilled := 0;
  FFinished := False;
  FFailed := False;
  FAborting := False;
  FErrMsg := '';

  FResume := TEvent.Create(nil, False, False, '');
  FYield := TEvent.Create(nil, False, False, '');
  FWorker := TLZHAMCompWorkerThread.Create(Self);
end;

destructor TLZHAMStreamComp.Destroy;
begin
  if Assigned(FWorker) then
  begin
    FAborting := True;
    FWorker.Terminate;
    // Every yield point rechecks Aborted immediately after resuming and
    // unwinds, and FinalYield does not wait, so ONE resume is enough to let
    // the worker run to completion. (TThread.Finished is also absent on
    // older Delphi versions.)
    FResume.SetEvent;
    FWorker.WaitFor;
    FWorker.Free;
    FWorker := nil;
  end;
  FResume.Free;
  FYield.Free;
  SetLength(FBlock, 0);
  inherited Destroy;
end;

function TLZHAMStreamComp.Aborted: Boolean;
begin
  // Only FAborting - TThread.CheckTerminated is PROTECTED in Delphi (it is
  // public in FPC), so FWorker.CheckTerminated does not compile there. The
  // destructor is the only thing that terminates this worker and it sets
  // FAborting first, so this flag alone is sufficient.
  Result := FAborting;
end;

function TLZHAMStreamComp.Compress(pIn: puint8; in_size: NativeUInt;
  out in_consumed: NativeUInt; pOut: puint8; out_cap: NativeUInt;
  out out_written: NativeUInt; no_more_input: Boolean): TLZHAMStreamCompStatus;
begin
  in_consumed := 0;
  out_written := 0;
  if FFailed then begin Result := LZHAM_CSTREAM_FAILED; Exit; end;
  if FFinished then begin Result := LZHAM_CSTREAM_SUCCESS; Exit; end;

  FpIn := pIn; FInSize := in_size; FInConsumed := 0; FNoMoreInput := no_more_input;
  FpOut := pOut; FOutCap := out_cap; FOutWritten := 0;

  FResume.SetEvent;
  FYield.WaitFor(INFINITE);

  in_consumed := FInConsumed;
  out_written := FOutWritten;
  Result := FYieldStatus;
end;

procedure TLZHAMStreamComp.YieldToCaller(st: TLZHAMStreamCompStatus);
begin
  FYieldStatus := st;
  FYield.SetEvent;
  FResume.WaitFor(INFINITE);
end;

// Terminal yield: publish the status and return WITHOUT waiting on FResume.
// The stream is over - Compress() short-circuits on FFinished/FFailed from
// here on, so no further resume is ever sent. Waiting here is what let the
// destructor deadlock against a worker unwinding from an abort.
procedure TLZHAMStreamComp.FinalYield(st: TLZHAMStreamCompStatus);
begin
  FYieldStatus := st;
  FYield.SetEvent;
end;

// Block until at least one input byte is available, or return False at EOF.
function TLZHAMStreamComp.PullInput: Boolean;
begin
  while FInConsumed >= FInSize do
  begin
    if FNoMoreInput then begin Result := False; Exit; end;
    YieldToCaller(LZHAM_CSTREAM_NEEDS_MORE_INPUT);
    if Aborted then begin Result := False; Exit; end;
  end;
  Result := True;
end;

// Emit n bytes from pSrc to the caller's output buffer, yielding
// HAS_MORE_OUTPUT whenever it fills.
procedure TLZHAMStreamComp.EmitBytes(pSrc: puint8; n: NativeUInt);
var chunk: NativeUInt;
begin
  while n > 0 do
  begin
    if FOutWritten >= FOutCap then
    begin
      YieldToCaller(LZHAM_CSTREAM_HAS_MORE_OUTPUT);
      if Aborted then Exit;
    end;
    chunk := FOutCap - FOutWritten;
    if chunk > n then chunk := n;
    Move(pSrc^, FpOut[FOutWritten], chunk);
    Inc(pSrc, chunk);
    Inc(FOutWritten, chunk);
    Dec(n, chunk);
  end;
end;

procedure TLZHAMStreamComp.WorkerBody;
var
  bc: TLZHAMBlockCompressor;
  eof_reached: Boolean;
  take: uint;
begin
  bc := TLZHAMBlockCompressor.Create;
  try
    if not bc.Init(FParams) then
    begin
      FFailed := True; FFinished := True;
      FErrMsg := 'LZHAM: compressor init failed';
      FinalYield(LZHAM_CSTREAM_FAILED); Exit;
    end;

    eof_reached := False;
    while not eof_reached do
    begin
      // Fill the block staging buffer up to FBlockSize.
      while FBlockFilled < FBlockSize do
      begin
        if not PullInput then
        begin
          eof_reached := True;
          Break;
        end;
        take := FBlockSize - FBlockFilled;
        if take > (FInSize - FInConsumed) then take := FInSize - FInConsumed;
        Move((FpIn + FInConsumed)^, FBlock[FBlockFilled], take);
        Inc(FBlockFilled, take);
        Inc(FInConsumed, take);
      end;

      if Aborted then
      begin
        FFailed := True; FFinished := True;
        FinalYield(LZHAM_CSTREAM_FAILED); Exit;
      end;

      if FBlockFilled > 0 then
      begin
        bc.ResetOutput;
        if not bc.CompressBlock(@FBlock[0], FBlockFilled) then
        begin
          FFailed := True; FFinished := True;
          FErrMsg := 'LZHAM: block compress failed';
          FinalYield(LZHAM_CSTREAM_FAILED); Exit;
        end;
        EmitBytes(bc.OutputPtr, bc.OutputLen);
        FBlockFilled := 0;
      end;
    end;

    // final block (EOF + adler32)
    bc.ResetOutput;
    if not bc.SendFinalBlock then
    begin
      FFailed := True; FFinished := True;
      FErrMsg := 'LZHAM: final block failed';
      FinalYield(LZHAM_CSTREAM_FAILED); Exit;
    end;
    EmitBytes(bc.OutputPtr, bc.OutputLen);

  finally
    bc.Free;
  end;

  FFinished := True;
  FinalYield(LZHAM_CSTREAM_SUCCESS);
end;

end.
