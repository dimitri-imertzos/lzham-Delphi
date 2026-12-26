unit Init;

interface

uses System.Types, Math, System.StrUtils, System.SysUtils;

type
  TArgParser = class(TObject)
  private
    FArgs: TStringDynArray;
  public
    constructor Create(Arguments: TStringDynArray);
    destructor Destroy; override;
    procedure Add(Arguments: String);
    function AsInt64EX(Parameter: String; minN, maxN, Default: Int64;
      Index: Int64 = 0): Int64;
    function AsString(Parameter: String; Index: integer = 0;
      Default: String = ''): String;
    function AsInteger(Parameter: String; Index: integer = 0;
      Default: integer = 0): integer;
    function AsIntegerEX(Parameter: String; minN, maxN, Default: integer;
      Index: integer = 0): integer;
    function AsFloat(Parameter: String; Index: integer = 0;
      Default: Single = 0.00): Single;
    function AsBoolean(Parameter: String; Index: integer = 0;
      Default: boolean = False): boolean;
    function AsRawBytestring(Parameter: String; Index: integer = 0;
      Default: RawBytestring = ''): RawBytestring;
    function AsInt64(Parameter: String; Index: integer = 0;
      Default: Int64 = 0): Int64;
  end;

function DecodeStr(str, Dec: string; Count: integer = integer.MaxValue - 1)
  : TStringDynArray;
function ExtractAfterColon(const AInput: string): string;
function ExtractBeforeColon(const AInput: string): string;
function ExtractAsInteger(const text, Flag: string;
  const Default, Min, Max: integer): integer;
function PowerOf(InputN: integer; Opr: integer = 1024;
  Power: Cardinal = 2): Int64;
function ExtractAsBoolean(const text, Flag: string;
  const Default: boolean): boolean;
function ParseSizeStringEx(const SizeStr: string; DefaultUnit: string = 'mb'): Int64;
  function ExtractasString(const text, Flag: string;
    const Default: String): String;
implementation

  function ExtractasString(const text, Flag: string;
    const Default: String): String;
  var
    PosStart, PosEnd: integer;
  begin
    PosStart := Pos(Flag, text);
    if PosStart > 0 then
    begin
      PosStart := PosStart + Length(Flag);

      PosEnd := Pos(' ', Copy(text, PosStart, MaxInt));
      if PosEnd = 0 then
        PosEnd := Length(text) + 1
      else
        PosEnd := PosStart + PosEnd - 1;

      result := Copy(text, PosStart, PosEnd - PosStart);
    end
    else
      result := Default;
  end;

function ParseSizeStringEx(const SizeStr: string; DefaultUnit: string): Int64;
var
  ValueStr: string;
  Suffix: string;
  i: Integer;
  Multiplier: Int64;
  NumericValue: Extended;
begin
  Result := 0;

  if SizeStr = '' then
    Exit;

  // Extract numeric part and suffix
  ValueStr := '';
  for i := 1 to Length(SizeStr) do
  begin
    if CharInSet(SizeStr[i], ['0'..'9', '.', ',']) then
      ValueStr := ValueStr + SizeStr[i]
    else
      Break;
  end;

  // Get suffix (remaining characters)
  Suffix := TrimRight(Copy(SizeStr, Length(ValueStr) + 1, MaxInt));

  // If no suffix provided, use the default unit
  if Suffix = '' then
    Suffix := DefaultUnit;

  Suffix := LowerCase(Suffix);

  // Replace comma with dot for decimal parsing
  ValueStr := StringReplace(ValueStr, ',', '.', [rfReplaceAll]);

  // Convert to numeric value
  if not TryStrToFloat(ValueStr, NumericValue) then
    raise Exception.CreateFmt('Invalid numeric value: "%s"', [ValueStr]);

  // Determine multiplier based on suffix
  if (Suffix = 'b') or (Suffix = 'byte') or (Suffix = 'bytes') then
    Multiplier := 1
  else if (Suffix = 'k') or (Suffix = 'kb') or (Suffix = 'kib') then
    Multiplier := 1024
  else if (Suffix = 'm') or (Suffix = 'mb') or (Suffix = 'mib') then
    Multiplier := 1024 * 1024
  else if (Suffix = 'g') or (Suffix = 'gb') or (Suffix = 'gib') then
    Multiplier := 1024 * 1024 * 1024
  else if (Suffix = 't') or (Suffix = 'tb') or (Suffix = 'tib') then
    Multiplier := Int64(1024) * 1024 * 1024 * 1024
  else
    raise Exception.CreateFmt('Unknown size suffix: "%s"', [Suffix]);

  Result := Round(NumericValue * Multiplier);

  if Result <= 0 then
    raise Exception.Create('Size must be greater than 0');
end;

function ExtractAsBoolean(const text, Flag: string;
  const Default: boolean): boolean;
var
  PosStart, PosEnd, helper1: integer;
  Extracted: string;
begin
  PosStart := Pos(Flag, text);
  if PosStart > 0 then
  begin
    PosStart := PosStart + Length(Flag);

    PosEnd := Pos(' ', Copy(text, PosStart, MaxInt));
    if PosEnd = 0 then
      PosEnd := Length(text) + 1
    else
      PosEnd := PosStart + PosEnd - 1;
    Extracted := Copy(text, PosStart, PosEnd - PosStart);
    try
      begin
        helper1 := StrToInt(Extracted);
        if helper1 = 1 then
          Result := True
        else if helper1 = 0 then
          Result := False
        else
          Result := Default;
      end;

    except
      Result := Default;
    end;
  end
  else
    Result := Default;
end;

function PowerOf(InputN: integer; Opr: integer; Power: Cardinal): Int64;
var
  K: Int64;
  i: Cardinal;
begin
  K := Opr;

  for i := 1 to Power - 1 do
    K := K * Opr;

  Result := InputN * K;
end;

function ExtractAsInteger(const text, Flag: string;
  const Default, Min, Max: integer): integer;
var
  PosStart, PosEnd: integer;
  Extracted: string;
begin
  PosStart := Pos(Flag, text);
  if PosStart > 0 then
  begin
    PosStart := PosStart + Length(Flag);

    PosEnd := Pos(' ', Copy(text, PosStart, MaxInt));
    if PosEnd = 0 then
      PosEnd := Length(text) + 1
    else
      PosEnd := PosStart + PosEnd - 1;
    Extracted := Copy(text, PosStart, PosEnd - PosStart);
    try
      begin
        Result := StrToInt(Extracted);
        if (Result >= Min) and (Result <= Max) then
          Result := Result
        else
          Result := Default;
      end;

    except
      Result := Default;
    end;
  end
  else
    Result := Default;
end;

function ExtractBeforeColon(const AInput: string): string;
var
  ColonPos: integer;
begin
  ColonPos := Pos(':', AInput);
  if ColonPos > 0 then
    Result := Copy(AInput, 1, ColonPos - 1) // Extract substring before ':'
  else
    Result := AInput; // Return the whole string if ':' is not found
end;

function ExtractAfterColon(const AInput: string): string;
var
  ColonPos: integer;

begin
  Result := '';
  ColonPos := Pos(':', AInput);

  if ColonPos > 0 then
    Result := Copy(AInput, ColonPos + 1, Length(AInput) - ColonPos)

end;

constructor TArgParser.Create(Arguments: TStringDynArray);
var
  i: integer;
begin
  inherited Create;
  SetLength(FArgs, Length(Arguments));
  for i := Low(FArgs) to High(FArgs) do
    FArgs[i] := Arguments[i];
end;

destructor TArgParser.Destroy;
begin
  SetLength(FArgs, 0);
  inherited Destroy;
end;

procedure TArgParser.Add(Arguments: String);
var
  i: integer;
  List: TStringDynArray;
begin
  if Arguments = '' then
    Exit;
  List := DecodeStr(Arguments, ' ');
  for i := Low(List) to High(List) do
    Insert(List[i], FArgs, Length(FArgs));
end;

function TArgParser.AsString(Parameter: String; Index: integer;
  Default: String): String;
var
  i, J: integer;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        Result := FArgs[i].Substring(Parameter.Length);
        Break;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsInteger(Parameter: String; Index: integer;
  Default: integer): integer;
var
  i, J: integer;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        try
          Result := FArgs[i].Substring(Parameter.Length).ToInteger;
          Break;
        except
        end;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsInt64(Parameter: String; Index: integer;
  Default: Int64): Int64;
var
  i, J: Int64;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        try
          Result := FArgs[i].Substring(Parameter.Length).ToInt64();
          Break;
        except
        end;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsFloat(Parameter: String; Index: integer;
  Default: Single): Single;
var
  i, J: integer;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        try
          Result := FArgs[i].Substring(Parameter.Length).ToSingle;
          Break;
        except
        end;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsRawBytestring(Parameter: String; Index: integer;
  Default: RawBytestring): RawBytestring;
var
  i, J: integer;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        Result := FArgs[i].Substring(Parameter.Length);
        Break;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsBoolean(Parameter: String; Index: integer;
  Default: boolean): boolean;
var
  i, J: integer;
begin
  Result := Default;
  J := 0;
  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J >= Index then
      begin
        if SameText(Parameter, FArgs[i]) then
        begin
          Result := True;
          Break;
        end
        else
          try
            Result := FArgs[i].Substring(Parameter.Length).ToBoolean;
            Break;
          except
          end;
      end
      else
        Inc(J);
    end;
end;

function DecodeStr(str, Dec: string; Count: integer): TStringDynArray;
var
  tmp, S: string;
  i: integer;
begin
  tmp := str;
  SetLength(Result, Succ(Min(Length(tmp) - Length(ReplaceText(tmp, Dec, '')
    ), Count)));
  for i := Low(Result) to High(Result) do
  begin
    if i = High(Result) then
      Result[i] := tmp
    else
    begin
      S := Copy(tmp, 1, Pos(Dec, tmp) - 1);
      Delete(tmp, 1, Pos(Dec, tmp));
      Result[i] := S;
    end;
  end;
end;

function AnsiDecodeStr(str, Dec: Ansistring): TArray<Ansistring>;
var
  tmp, S: Ansistring;
  i: integer;
begin
  tmp := str + Dec;
  SetLength(Result, Length(tmp) - Length(AnsiReplaceText(tmp, Dec, '')));
  for i := Low(Result) to High(Result) do
  begin
    S := Copy(tmp, 1, AnsiPos(Dec, tmp) - 1);
    Delete(tmp, 1, AnsiPos(Dec, tmp));
    Result[i] := S;
  end;
end;

function TArgParser.AsIntegerEX(Parameter: String; minN, maxN, Default: integer;
  Index: integer): integer;
var
  i, J: integer;
  ParsedValue: integer;
begin
  Result := Default;
  J := 0;

  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J = Index then
      begin
        try
          ParsedValue := FArgs[i].Substring(Parameter.Length).ToInteger;
          if (ParsedValue >= minN) and (ParsedValue <= maxN) then
            Result := ParsedValue
          else
            Result := Default;
        except
          Result := Default;
        end;
        Exit;
      end
      else
        Inc(J);
    end;
end;

function TArgParser.AsInt64EX(Parameter: String; minN, maxN, Default: Int64;
  Index: Int64): Int64;
var
  i, J: Int64;
  ParsedValue: Int64;
  ValueStr: string;
begin
  Result := Default;
  J := 0;

  for i := Low(FArgs) to High(FArgs) do
    if FArgs[i].StartsWith(Parameter, False) then
    begin
      if J = Index then
      begin
        ValueStr := FArgs[i].Substring(Parameter.Length).Trim;
        if ValueStr = '' then
          Exit(Default);

        try
          ParsedValue := StrToInt64(ValueStr);
          if (ParsedValue >= minN) and (ParsedValue <= maxN) then
            Result := ParsedValue
          else
            Result := Default;
        except
          Result := Default;
        end;

        Exit;
      end
      else
        Inc(J);
    end;
end;

end.
