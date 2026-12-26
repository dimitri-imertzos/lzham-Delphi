unit common;

interface

uses system.classes, init, system.StrUtils,System.SyncObjs, Math, System.SysUtils, Winapi.Windows ;

resourcestring
  SUnknown = '<unknown>';
  SInvalidInteger = '''%s'' is not a valid integer value';
  SInvalidInteger2 = '''%s'' is not a valid integer value for %s type';
  SInvalidFloat = '''%s'' is not a valid floating point value';
  SInvalidFloat2 = '''%s'' is not a valid floating point value for %s type';
  SInvalidCurrency = '''%s'' is not a valid currency value';
  SInvalidDate = '''%s'' is not a valid date';
  SInvalidTime = '''%s'' is not a valid time';
  SInvalidDateTime = '''%s'' is not a valid date and time';
  SInvalidDateTimeFloat = '''%g'' is not a valid date and time';
  SInvalidTimeStamp = '''%d.%d'' is not a valid timestamp';
  SInvalidGUID = '''%s'' is not a valid GUID value';
  SInvalidBoolean = '''%s'' is not a valid boolean value';
  STimeEncodeError = 'Invalid argument to time encode';
  SDateEncodeError = 'Invalid argument to date encode';
  SOutOfMemory = 'Out of memory';
  SInOutError = 'I/O error %d';
  SFileNotFound = 'File not found';
  SInvalidFilename = 'Invalid filename' deprecated
    'Use SInvalidUnknownFilename';
  SInvalidUnknownFilename = 'Invalid filename';
  STooManyOpenFiles = 'Too many open files';
  SAccessDenied = 'File access denied';
  SEndOfFile = 'Read beyond end of file';
  SDiskFull = 'Disk full';
  SInvalidInput = 'Invalid numeric input';
  SDivByZero = 'Division by zero';
  SRangeError = 'Range check error';
  SIntOverflow = 'Integer overflow';
  SInvalidOp = 'Invalid floating point operation';
  SZeroDivide = 'Floating point division by zero';
  SOverflow = 'Floating point overflow';
  SUnderflow = 'Floating point underflow';
  SInvalidPointer = 'Invalid pointer operation';
  SInvalidCast = 'Invalid class typecast';

type
    TFileStreamEx = class(TStream)
  private
    FFileName: String;
    FViewSize: integer;
    FStream: TFileStream;
    FPosition, FSize, FMaxSize: Int64;
    FMapPos, FMapSize: Int64;
    FSysInfo: TSystemInfo;
    FMapHandle: THandle;
    FMapBuffer: Pointer;
    function CalcPos(APos: Int64): Int64;
    function CalcSize(ASize: Int64): Int64;
    procedure IncSize(ANewSize: Int64);
    function DoMap(APosition: Int64): boolean;
  public
    constructor Create(const AFileName: String; AViewSize: integer = $400000);
    destructor Destroy; override;
    procedure SetSize(const NewSize: Int64); override;
    procedure SetSize(NewSize: Longint); override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    function Map(APosition: Int64; ASize: NativeInt): Pointer;
    function CopyTo(Dest: TStream; Count: Int64 = 0): Int64;
    procedure Update;
    procedure Fill(Value: Byte; Count: Int64);
    property FileName: String read FFileName;
  end;

    TMemoryStreamEx = class(TMemoryStream)
  private const
    FIncSize = $2000000;
  private
    FOwnMemory: boolean;
    FMemory: Pointer;
    FMaxSize: NativeInt;
    FSize, FPosition: NativeInt;
    FCanAccess: boolean;
    FAccessCount: integer;
  public
    constructor Create(AOwnMemory: boolean = True; const AMemory: Pointer = nil;
      AMaxSize: NativeInt = 0); overload;
    destructor Destroy; override;
    procedure SetSize(const NewSize: Int64); override;
    procedure SetSize(NewSize: Longint); override;
    function Read(var Buffer; Count: NativeInt): NativeInt; override;
    function Write(const Buffer; Count: NativeInt): NativeInt; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    procedure Update(const AMemory: Pointer = nil; AMaxSize: NativeInt = 0);
    function Enter: boolean;
    procedure Leave;
  end;

  TDataStore = class(TObject)
  public
    function Slot(Index: integer): TMemoryStream; virtual; abstract;
    function Position(Index: integer): Int64; virtual; abstract;
    function Size(Index: integer): NativeInt; virtual; abstract;
    function ActualSize(Index: integer): NativeInt; virtual; abstract;
    function Slots: NativeInt; virtual; abstract;
    function Done: boolean; virtual; abstract;
  end;

  TDataStore1 = class(TDataStore)
  private const
    FBufferSize = 65536;
  private
    FSync: TCriticalSection;
    FInput: TStream;
    FTemp: TFileStreamEx;
    FTempFile: String;
    FTempPos: Int64;
    FBuffer: array [0 .. FBufferSize - 1] of Byte;
    FDynamic: boolean;
    FIndex: integer;
    FSlots, FSize: NativeInt;
    FMemPtr: Pointer;
    FMemStm: TMemoryStreamEx;
    FMemData: TArray<TMemoryStreamEx>;
    FPositions: TArray<Int64>;
    FDone, FFirstRead, FLastRead: boolean;
  public
    constructor Create(AInput: TStream; ADynamic: boolean;
      ASlots, ASize: NativeInt; ATempFile: String = 'datastore.tmp');
    destructor Destroy; override;
    procedure ChangeInput(AInput: TStream);
    function Read(Index: integer; Position: NativeInt; var Buffer;
      Count: integer): integer;
    function Slot(Index: integer): TMemoryStream; override;
    function Position(Index: integer): Int64; override;
    function Size(Index: integer): NativeInt; override;
    function ActualSize(Index: integer): NativeInt; override;
    function Slots: NativeInt; override;
    function Done: boolean; override;
    procedure Load;
    procedure LoadEx;
  end;



procedure ShowMessage(Msg: string; Caption: string = '');
function CopyStream(AStream1, AStream2: TStream; ASize: Int64 = Int64.MaxValue;
  ACallback: TFunc<Int64, Boolean> = nil): Int64;

implementation

  function FileSize(const AFileName: string): Int64;
  var
    AttributeData: TWin32FileAttributeData;
  begin
    if GetFileAttributesEx(PChar(AFileName), GetFileExInfoStandard,
      @AttributeData) then
    begin
      Int64Rec(result).Lo := AttributeData.nFileSizeLow;
      Int64Rec(result).Hi := AttributeData.nFileSizeHigh;
    end
    else
      result := 0;
  end;


  procedure CloseHandleEx(var Handle: THandle);
  var
    lpdwFlags: dword;
  begin
    if Handle = 0 then
      Exit;
    if GetHandleInformation(Handle, lpdwFlags) then
      if lpdwFlags <> HANDLE_FLAG_PROTECT_FROM_CLOSE then
      begin
        CloseHandle(Handle);
        Handle := 0;
      end;
  end;

function CopyStream(AStream1, AStream2: TStream; ASize: Int64;
  ACallback: TFunc<Int64, Boolean>): Int64;
const
  FBufferSize = 65536;
var
  i: integer;
  FSize: Int64;
  FBuff: array [0 .. FBufferSize - 1] of Byte;
begin
  Result := 0;
  if ASize <= 0 then
    Exit;
  FSize := ASize;
  i := AStream1.Read(FBuff[0], Min(FBufferSize, FSize));
  while i > 0 do
  begin
    AStream2.WriteBuffer(FBuff[0], i);
    Dec(FSize, i);
    if Assigned(ACallback) then
      if not ACallback(ASize - FSize) then
        Break;
    Result := ASize - FSize;
    i := AStream1.Read(FBuff[0], Min(FBufferSize, FSize));
  end;
end;

procedure ShowMessage(Msg: string; Caption: string = '');
begin
  MessageBox(0, PChar(Msg), PChar(Caption), MB_OK or MB_TASKMODAL);
end;

function CompressionEnumerationAdvanced(Method: String): string;
var
  MainParse, CodecParser: TArgParser;
  PS_, MT_: TArray<String>;
  Ret, ret2: String;
  i: integer;
  Entry, Precomp: TArray<String>;
  Sthe: TArray<TArray<String>>;

begin
  try
    Method := '-' + Method;
    Insert(Method, PS_, Length(PS_));
    MainParse := TArgParser.Create(PS_);
    MT_ := DecodeStr(MainParse.AsString('-m'), '+');
    CodecParser := TArgParser.Create(MT_);
    Ret := ExtractBeforeColon(MT_[i]); // Codec name
    ret2 := ExtractAfterColon(MT_[i]); // Parameters

    SetLength(Entry, 2);
    Entry[0] := Ret; // Codec
    Entry[1] := ret2; // Params

    Insert(Entry, Sthe, Length(Sthe));
    case IndexText(Ret, ['rep']) of
      0:
        begin
          MT_[i] := StringReplace(MT_[i], ':', ' -', [rfReplaceAll]);

        end;
    end;

  finally
    MainParse.Free;
    CodecParser.Free;
  end;

end;

  constructor TMemoryStreamEx.Create(AOwnMemory: boolean;
    const AMemory: Pointer; AMaxSize: NativeInt);
  begin
    inherited Create;
    FOwnMemory := AOwnMemory;
    FMemory := AMemory;
    SetPointer(FMemory, 0);
    FMaxSize := AMaxSize;
    FPosition := 0;
    FSize := 0;
    FCanAccess := True;
    FAccessCount := 0;
  end;

  destructor TMemoryStreamEx.Destroy;
  begin
    SetPointer(nil, 0);
    if FOwnMemory then
      FreeMemory(FMemory);
    inherited Destroy;
  end;

  procedure TMemoryStreamEx.SetSize(NewSize: Longint);
  begin
    SetSize(Int64(NewSize));
  end;

  procedure TMemoryStreamEx.SetSize(const NewSize: Int64);
  var
    OldPosition: NativeInt;
  begin
    OldPosition := FPosition;
    if NewSize <= FMaxSize then
      FSize := NewSize;
    if OldPosition > NewSize then
      Seek(0, soEnd);
  end;

  function TMemoryStreamEx.Read(var Buffer; Count: NativeInt): NativeInt;
  begin
    result := 0;
    if (FPosition >= 0) and (Count >= 0) then
    begin
      if FSize - FPosition > 0 then
      begin
        if FSize > Count + FPosition then
          result := Count
        else
          result := FSize - FPosition;
        Move((PByte(Memory) + FPosition)^, Buffer, result);
        Inc(FPosition, result);
      end;
    end;
  end;

  function TMemoryStreamEx.Write(const Buffer; Count: NativeInt): NativeInt;
  var
    LCount: Longint;
    LSize: NativeInt;
    LAccessCount: integer;
  begin
    result := 0;
    LCount := Count;
    if FOwnMemory and (FPosition + LCount > FMaxSize) then
    begin
      FCanAccess := False;
      Sleep(10);
      AtomicExchange(LAccessCount, FAccessCount);
      while LAccessCount > 0 do
      begin
        Sleep(1);
        AtomicExchange(LAccessCount, FAccessCount);
      end;
      LSize := IfThen((FPosition + LCount) mod FIncSize = 0,
        FIncSize * ((FPosition + LCount) div FIncSize),
        FIncSize + FIncSize * ((FPosition + LCount) div FIncSize));
      if FMaxSize = 0 then
      begin
        FMemory := GetMemory(LSize);
        FMaxSize := LSize;
      end
      else
      begin
        FMemory := ReallocMemory(FMemory, LSize);
        FMaxSize := LSize;
      end;
      SetPointer(FMemory, FMaxSize);
      FCanAccess := True;
    end;
    if FPosition + LCount > FMaxSize then
      LCount := FMaxSize - FPosition;
    if (FPosition >= 0) and (LCount >= 0) then
    begin
      System.Move(Buffer, (PByte(Memory) + FPosition)^, LCount);
      Inc(FPosition, LCount);
      if FPosition > FSize then
        FSize := FPosition;
      result := LCount;
    end;
  end;

  function TMemoryStreamEx.Seek(const Offset: Int64;
    Origin: TSeekOrigin): Int64;
  begin
    case Origin of
      soBeginning:
        FPosition := Offset;
      soCurrent:
        Inc(FPosition, Offset);
      soEnd:
        FPosition := FSize + Offset;
    end;
    result := Min(FPosition, FMaxSize);
  end;

  procedure TMemoryStreamEx.Update(const AMemory: Pointer; AMaxSize: NativeInt);
  var
    LSize: NativeInt;
  begin
    if FOwnMemory then
      FreeMemory(FMemory);
    LSize := Min(FSize, AMaxSize);
    FMemory := AMemory;
    SetPointer(AMemory, LSize);
    FMaxSize := AMaxSize;
    SetSize(LSize);
  end;

  function TMemoryStreamEx.Enter: boolean;
  begin
    result := FCanAccess;
    if result then
      AtomicIncrement(FAccessCount);
  end;

  procedure TMemoryStreamEx.Leave;
  begin
    AtomicDecrement(FAccessCount);
  end;



  constructor TFileStreamEx.Create(const AFileName: string; AViewSize: integer);
    function FSMode(OpenAndUse: boolean): Word;
    begin
      if OpenAndUse then
        result := fmOpenReadWrite or fmShareDenyNone
      else
        result := fmCreate or fmShareDenyNone;
    end;

  var
    I64: Int64;
  begin
    inherited Create;
    FFileName := AFileName;
    if AViewSize <= 0 then
      raise ERangeError.CreateRes(@SRangeError);
    FViewSize := AViewSize;
    FStream := TFileStream.Create(AFileName, FSMode(FileExists(AFileName)));
    FPosition := 0;
    FSize := FileSize(FStream.FileName);
    FMaxSize := FSize;
    GetSystemInfo(FSysInfo);
    FMapHandle := 0;
    if FMaxSize > 0 then
      FMapHandle := CreateFileMapping(FStream.Handle, nil, PAGE_READWRITE,
        Int64Rec(FMaxSize).Hi, Int64Rec(FMaxSize).Lo, '');
  end;

  destructor TFileStreamEx.Destroy;
  begin
    if Assigned(FMapBuffer) then
    begin
      UnMapViewOfFile(FMapBuffer);
      FMapBuffer := nil;
    end;
    CloseHandleEx(FMapHandle);
    FStream.Size := FSize;
    FStream.Free;
    inherited Destroy;
  end;

  function TFileStreamEx.CalcPos(APos: Int64): Int64;
  begin
    result := FSysInfo.dwAllocationGranularity *
      (APos div FSysInfo.dwAllocationGranularity);
  end;

  function TFileStreamEx.CalcSize(ASize: Int64): Int64;
  begin
    result := IfThen(ASize mod FViewSize = 0, FViewSize * (ASize div FViewSize),
      FViewSize + FViewSize * (ASize div FViewSize));
  end;

  procedure TFileStreamEx.IncSize(ANewSize: Int64);
  var
    LSize: Int64;
  begin
    if Assigned(FMapBuffer) then
    begin
      UnMapViewOfFile(FMapBuffer);
      FMapBuffer := nil;
    end;
    CloseHandleEx(FMapHandle);
    FMaxSize := CalcSize(ANewSize);
    FStream.Size := FMaxSize;
    if FMaxSize > 0 then
      FMapHandle := CreateFileMapping(FStream.Handle, nil, PAGE_READWRITE,
        Int64Rec(FMaxSize).Hi, Int64Rec(FMaxSize).Lo, '');
  end;

  function TFileStreamEx.DoMap(APosition: Int64): boolean;
  begin
    FMapPos := CalcPos(APosition);
    FMapSize := Min(FMaxSize - FMapPos, FViewSize);
    if Assigned(FMapBuffer) then
    begin
      UnMapViewOfFile(FMapBuffer);
      FMapBuffer := nil;
    end;
    if FMapHandle <> 0 then
      FMapBuffer := MapViewOfFile(FMapHandle, FILE_MAP_ALL_ACCESS,
        Int64Rec(FMapPos).Hi, Int64Rec(FMapPos).Lo, FMapSize);
    result := Assigned(FMapBuffer);
  end;

  procedure TFileStreamEx.SetSize(NewSize: Longint);
  begin
    SetSize(Int64(NewSize));
  end;

  procedure TFileStreamEx.SetSize(const NewSize: Int64);
  var
    OldPosition: NativeInt;
  begin
    OldPosition := FPosition;
    if NewSize <= FMaxSize then
      FSize := NewSize;
    if OldPosition > NewSize then
      Seek(0, soEnd);
  end;

  function TFileStreamEx.Read(var Buffer; Count: Longint): Longint;
  begin
    result := 0;
    if (FPosition >= 0) and (Count >= 0) then
    begin
      if FSize - FPosition > 0 then
      begin
        if (Assigned(FMapBuffer) = False) or
          (InRange(FPosition, FMapPos, FMapPos + FMapSize - 1) = False) then
          if not DoMap(FPosition) then
            Exit(0);
        if FSize > Count + FPosition then
          result := Count
        else
          result := FSize - FPosition;
        result := Min(result, FMapSize + FMapPos - FPosition);
        Move((PByte(FMapBuffer) + NativeInt(FPosition - FMapPos))^,
          Buffer, result);
        Inc(FPosition, result);
      end;
    end;
  end;

  function TFileStreamEx.Write(const Buffer; Count: Longint): Longint;
  var
    LCount: Longint;
  begin
    result := 0;
    LCount := Count;
    if (FPosition >= 0) and (LCount >= 0) then
    begin
      if FPosition + LCount > FMaxSize then
        IncSize(FPosition + LCount);
      if (Assigned(FMapBuffer) = False) or
        (InRange(FPosition, FMapPos, FMapPos + FMapSize - 1) = False) then
        if not DoMap(FPosition) then
          Exit(0);
      LCount := Min(LCount, FMapSize + FMapPos - FPosition);
      Move(Buffer, (PByte(FMapBuffer) + NativeInt(FPosition - FMapPos))
        ^, LCount);
      Inc(FPosition, LCount);
      if FPosition > FSize then
        FSize := FPosition;
      result := LCount;
    end;
  end;



  function TFileStreamEx.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
  begin
    case Origin of
      soBeginning:
        FPosition := Offset;
      soCurrent:
        Inc(FPosition, Offset);
      soEnd:
        FPosition := FSize + Offset;
    end;
    result := Min(FPosition, FMaxSize);
  end;

  function TFileStreamEx.Map(APosition: Int64; ASize: NativeInt): Pointer;
  begin
    result := nil;
    FMapPos := CalcPos(APosition);
    FMapSize := Min(FMaxSize - FMapPos, ASize);
    if Assigned(FMapBuffer) then
    begin
      UnMapViewOfFile(FMapBuffer);
      FMapBuffer := nil;
    end;
    if FMapHandle <> 0 then
      FMapBuffer := MapViewOfFile(FMapHandle, FILE_MAP_ALL_ACCESS,
        Int64Rec(FMapPos).Hi, Int64Rec(FMapPos).Lo, FMapSize);
    result := FMapBuffer;
  end;

  function TFileStreamEx.CopyTo(Dest: TStream; Count: Int64): Int64;
  var
    LCount: Longint;
    LSize: Int64;
  begin
    if Count <= 0 then
    begin
      FPosition := 0;
      LSize := FSize;
    end
    else
      LSize := Count;
    while LSize > 0 do
      if FPosition >= 0 then
      begin
        if FPosition + LSize > FMaxSize then
          IncSize(FPosition + LSize);
        if (Assigned(FMapBuffer) = False) or
          (InRange(FPosition, FMapPos, FMapPos + FMapSize - 1) = False) then
          if not DoMap(FPosition) then
            Exit;
        LCount := Min(LSize, FMapSize + FMapPos - FPosition);
        Dest.WriteBuffer((PByte(FMapBuffer) + NativeInt(FPosition - FMapPos))
          ^, LCount);
        Inc(FPosition, LCount);
        if FPosition > FSize then
          FSize := FPosition;
        Dec(LSize, LCount);
      end;
  end;

  procedure TFileStreamEx.Update;
  begin
    if Assigned(FMapBuffer) then
    begin
      UnMapViewOfFile(FMapBuffer);
      FMapBuffer := nil;
    end;
    CloseHandleEx(FMapHandle);
    FMaxSize := FSize;
    FStream.Size := FMaxSize;
    if FMaxSize > 0 then
      FMapHandle := CreateFileMapping(FStream.Handle, nil, PAGE_READWRITE,
        Int64Rec(FMaxSize).Hi, Int64Rec(FMaxSize).Lo, '');
  end;

  procedure TFileStreamEx.Fill(Value: Byte; Count: Int64);
  var
    LCount: Longint;
    LSize: Int64;
  begin
    LSize := Count;
    while LSize > 0 do
      if FPosition >= 0 then
      begin
        if FPosition + LSize > FMaxSize then
          IncSize(FPosition + LSize);
        if (Assigned(FMapBuffer) = False) or
          (InRange(FPosition, FMapPos, FMapPos + FMapSize - 1) = False) then
          if not DoMap(FPosition) then
            Exit;
        LCount := Min(LSize, FMapSize + FMapPos - FPosition);
        FillChar((PByte(FMapBuffer) + NativeInt(FPosition - FMapPos))^,
          LCount, Value);
        Inc(FPosition, LCount);
        if FPosition > FSize then
          FSize := FPosition;
        Dec(LSize, LCount);
      end;
  end;

  constructor TDataStore1.Create(AInput: TStream; ADynamic: boolean;
    ASlots, ASize: NativeInt; ATempFile: String);
  var
    i: integer;
  begin
    inherited Create;
    FSync := TCriticalSection.Create;
    FInput := AInput;
    FTemp := nil;
    FTempFile := ATempFile;
    FTempPos := 0;
    FDynamic := ADynamic;
    FIndex := 0;
    FSlots := ASlots;
    FSize := ASize;
    if FDynamic then
    begin
      FMemPtr := GetMemory((FSlots + 1) * FSize);
      FMemStm := TMemoryStreamEx.Create(False, FMemPtr, (FSlots + 1) * FSize);
      FMemStm.Size := (FSlots + 1) * FSize;
    end
    else
    begin
      FMemPtr := GetMemory(FSlots * FSize);
      FMemStm := TMemoryStreamEx.Create(False, FMemPtr, FSlots * FSize);
      FMemStm.Size := FSlots * FSize;
    end;
    SetLength(FMemData, FSlots);
    SetLength(FPositions, FSlots);
    for i := Low(FMemData) to High(FMemData) do
    begin
      if FDynamic then
        FMemData[i] := TMemoryStreamEx.Create(False,
          (PByte(FMemStm.Memory) + (i * FSize)), FSize * 2)
      else
        FMemData[i] := TMemoryStreamEx.Create(False,
          (PByte(FMemStm.Memory) + (i * FSize)), FSize);
      FPositions[i] := (i * FSize) - (Length(FMemData) * FSize);
    end;
    FDone := False;
    FFirstRead := True;
    FLastRead := False;
  end;

  destructor TDataStore1.Destroy;
  var
    i: integer;
  begin
    if Assigned(FTemp) then
    begin
      FTemp.Free;
      System.SysUtils.DeleteFile(FTempFile);
    end;
    for i := Low(FMemData) to High(FMemData) do
      FMemData[i].Free;
    FMemStm.Free;
    FreeMemory(FMemPtr);
    FSync.Free;
    inherited Destroy;
  end;

  procedure TDataStore1.ChangeInput(AInput: TStream);
  var
    i: integer;
  begin
    FInput := AInput;
    FIndex := 0;
    if FDynamic then
      FMemStm.Size := (FSlots + 1) * FSize
    else
      FMemStm.Size := FSlots * FSize;
    for i := Low(FMemData) to High(FMemData) do
    begin
      FMemData[i].Position := 0;
      FMemData[i].Size := 0;
      FPositions[i] := (i * FSize) - (Length(FMemData) * FSize);
    end;
    FDone := False;
    FFirstRead := True;
    FLastRead := False;
  end;

  function TDataStore1.Read(Index: integer; Position: NativeInt; var Buffer;
    Count: integer): integer;
  const
    BuffSize = 65536;
  var
    Buff: array [0 .. BuffSize - 1] of Byte;
    i: integer;
    LPos: NativeInt;
    LMemSize: NativeInt;
  begin
    result := 0;
    LPos := Position;
    LMemSize := 0;
    for i := Index to High(FMemData) do
      Inc(LMemSize, IfThen(i = High(FMemData), ActualSize(i), Size(i)));
    if LPos < LMemSize then
    begin
      i := Min(LMemSize - LPos, Count);
      Move((PByte(FMemData[Index].Memory) + LPos)^, Buffer, i);
      result := i;
    end
    else
    begin
      if Count = 0 then
        Exit;
      FSync.Acquire;
      try
        if not Assigned(FTemp) then
          FTemp := TFileStreamEx.Create(FTempFile, $100000);
        Dec(LPos, LMemSize);
        if LPos > FTemp.Size then
        begin
          FTemp.Position := FTemp.Size;
          while LPos > FTemp.Size do
          begin
            i := FInput.Read(Buff[0], BuffSize);
            if i = 0 then
              Exit;
            FTemp.WriteBuffer(Buff[0], i);
          end;
        end;
        if (LPos = FTemp.Position) and (LPos = FTemp.Size) then
        begin
          i := FInput.Read(Buffer, Count);
          FTemp.WriteBuffer(Buffer, i);
          result := i;
        end
        else
        begin
          FTemp.Position := LPos;
          result := FTemp.Read(Buffer, Count)
        end;
      finally
        FSync.Release;
      end;
    end;
  end;

  function TDataStore1.Slot(Index: integer): TMemoryStream;
  begin
    result := FMemData[Index];
  end;

  function TDataStore1.Position(Index: integer): Int64;
  begin
    result := FPositions[Index];
  end;

  function TDataStore1.Size(Index: integer): NativeInt;
  begin
    result := Min(FSize, FMemData[Index].Size);
  end;

  function TDataStore1.ActualSize(Index: integer): NativeInt;
  begin
    result := FMemData[Index].Size;
  end;

  function TDataStore1.Slots: NativeInt;
  begin
    result := FSlots;
  end;

  function TDataStore1.Done: boolean;
  begin
    result := FDone;
  end;

  procedure TDataStore1.Load;
  var
    i: integer;
    W, X: Int64;
  begin
    for i := Low(FMemData) to High(FMemData) do
      Inc(FPositions[i], Length(FMemData) * FSize);
    if FDynamic then
    begin
      if FFirstRead then
      begin
        FMemStm.Position := 0;
        FFirstRead := False;
      end
      else
      begin
        W := Min(FSize, Max(0, FMemStm.Position - (FSlots * FSize)));
        Move((PByte(FMemStm.Memory) + (FSlots * FSize))^, FMemStm.Memory^, W);
        FMemStm.Position := W;
      end;
      while FMemStm.Position < FMemStm.Size do
      begin
        if Assigned(FTemp) and (FTempPos < FTemp.Size) then
        begin
          FTemp.Position := FTempPos;
          X := FTemp.Read(FBuffer[0], Min(FMemStm.Size - FMemStm.Position,
            FBufferSize));
          Inc(FTempPos, X);
          if FTempPos = FTemp.Size then
          begin
            FTempPos := 0;
            FTemp.Size := 0;
          end;
        end
        else
          X := FInput.Read(FBuffer[0], Min(FMemStm.Size - FMemStm.Position,
            FBufferSize));
        if X > 0 then
          FMemStm.WriteBuffer(FBuffer[0], X)
        else
        begin
          FLastRead := True;
          Break;
        end;
      end;
      for i := Low(FMemData) to High(FMemData) do
        FMemData[i].Size :=
          Min(FSize * 2, Max(0, FMemStm.Position - (i * FSize)));
    end
    else
    begin
      FMemStm.Position := 0;
      while FMemStm.Position < FMemStm.Size do
      begin
        if Assigned(FTemp) and (FTempPos < FTemp.Size) then
        begin
          FTemp.Position := FTempPos;
          X := FTemp.Read(FBuffer[0], Min(FMemStm.Size - FMemStm.Position,
            FBufferSize));
          Inc(FTempPos, X);
          if FTempPos = FTemp.Size then
          begin
            FTempPos := 0;
            FTemp.Size := 0;
          end;
        end
        else
          X := FInput.Read(FBuffer[0], Min(FMemStm.Size - FMemStm.Position,
            FBufferSize));
        if X > 0 then
          FMemStm.WriteBuffer(FBuffer[0], X)
        else
        begin
          FDone := True;
          Break;
        end;
      end;
      for i := Low(FMemData) to High(FMemData) do
        FMemData[i].Size := Min(FSize, Max(0, FMemStm.Position - (i * FSize)));
    end;
    FDone := FMemData[0].Size = 0;
  end;

  procedure TDataStore1.LoadEx;
  var
    W, X: Int64;
  begin
    Inc(FPositions[FIndex], Length(FMemData) * FSize);
    if FDynamic then
    begin
      if FIndex = 0 then
      begin
        W := Min(FSize, Max(0, FMemStm.Position - (FSlots * FSize)));
        Move((PByte(FMemStm.Memory) + (FSlots * FSize))^, FMemStm.Memory^, W);
        FMemStm.Position := W;
      end;
      W := FMemStm.Position + FSize;
      while FMemStm.Position < W do
      begin
        if Assigned(FTemp) and (FTempPos < FTemp.Size) then
        begin
          FTemp.Position := FTempPos;
          X := FTemp.Read(FBuffer[0], Min(W - FMemStm.Position, FBufferSize));
          Inc(FTempPos, X);
          if FTempPos = FTemp.Size then
          begin
            FTempPos := 0;
            FTemp.Size := 0;
          end;
        end
        else
          X := FInput.Read(FBuffer[0], Min(W - FMemStm.Position, FBufferSize));
        if X > 0 then
          FMemStm.WriteBuffer(FBuffer[0], X)
        else
        begin
          FLastRead := True;
          Break;
        end;
      end;
      FMemData[FIndex].Size :=
        Min(FSize * 2, Max(0, FMemStm.Position - (FIndex * FSize)));
    end
    else
    begin
      FMemStm.Position := FIndex * FSize;
      W := FMemStm.Position + FSize;
      while FMemStm.Position < W do
      begin
        if Assigned(FTemp) and (FTempPos < FTemp.Size) then
        begin
          FTemp.Position := FTempPos;
          X := FTemp.Read(FBuffer[0], Min(W - FMemStm.Position, FBufferSize));
          Inc(FTempPos, X);
          if FTempPos = FTemp.Size then
          begin
            FTempPos := 0;
            FTemp.Size := 0;
          end;
        end
        else
          X := FInput.Read(FBuffer[0], Min(W - FMemStm.Position, FBufferSize));
        if X > 0 then
          FMemStm.WriteBuffer(FBuffer[0], X)
        else
        begin
          FDone := True;
          Break;
        end;
      end;
      FMemData[FIndex].Size :=
        Min(FSize, Max(0, FMemStm.Position - (FIndex * FSize)));
    end;
    Inc(FIndex);
    if FIndex = FSlots then
      FIndex := 0;
    FDone := FMemData[0].Size = 0;
  end;







end.
