unit LZHAM_PrefixCoding;
{
  LZHAM_PrefixCoding.pas

  Ported from:
    - lzham_huffman_codes.h / .cpp
        code_size_histogram, generate_huffman_codes, radix_sort_syms,
        calculate_minimum_redundancy (Moffat/Katajainen)
    - lzham_prefix_coding.h / .cpp
        limit_max_code_size, generate_codes, decoder_tables,
        generate_decoder_tables

  DECODER-CRITICAL parts:  code_size_histogram.init, generate_decoder_tables,
  TDecoderTables and get_unshifted_max_code.
  ENCODER parts (generate_huffman_codes etc.) are included for completeness so
  the symbol codec's encode side has them later.

  Byte-exact fidelity required. Overflow/range checks OFF: the code relies on
  32-bit wraparound and shifts by variable amounts.

  Target: FPC 3.2.2.
}

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}
{$Q-}
{$R-}
{$POINTERMATH ON}

interface

uses
  LZHAM_Types;

const
  cHuffmanMaxSupportedSyms   = 1024;
  cMaxExpectedHuffCodeSize   = 16;
  cMaxUnlimitedHuffCodeSize  = 32;

  cMaxSupportedSyms = 1024;  // prefix_coding::cMaxSupportedSyms
  cMaxTableBits     = 11;    // prefix_coding::cMaxTableBits

type
  // code_size_histogram (lzham_huffman_codes.h)
  Tcode_size_histogram = record
    m_num_codes: array[0..cMaxUnlimitedHuffCodeSize] of uint;
    procedure clear;
    procedure init(num_syms: uint; pCodesizes: puint8); overload;
    procedure init(code_size0, total_syms0, code_size1, total_syms1: uint); overload;
  end;

  // prefix_coding::decoder_tables.
  // NOTE: in the reference this is bitwise-copied; here m_lookup and
  // m_sorted_symbol_order are heap arrays we manage explicitly.
  TDecoderTables = record
    m_num_syms:               uint;
    m_total_used_syms:        uint;
    m_table_bits:             uint;
    m_table_shift:            uint;
    m_table_max_code:         uint;
    m_decode_start_code_size: uint;

    m_min_code_size:          uint8;
    m_max_code_size:          uint8;

    m_max_codes: array[0..cMaxExpectedHuffCodeSize] of uint;
    m_val_ptrs:  array[0..cMaxExpectedHuffCodeSize] of int32;

    m_cur_lookup_size:              uint;
    m_lookup:                       puint32;   // heap array [m_cur_lookup_size]

    m_cur_sorted_symbol_order_size: uint;
    m_sorted_symbol_order:          puint16;   // heap array

    function get_unshifted_max_code(len: uint): uint;
  end;
  PDecoderTables = ^TDecoderTables;

procedure DecoderTables_Init(var t: TDecoderTables);
procedure DecoderTables_Clear(var t: TDecoderTables);

function limit_max_code_size(num_syms: uint; pCodesizes: puint8;
  max_code_size: uint): Boolean;

function generate_codes(num_syms: uint; pCodesizes: puint8;
  pCodes: puint16): Boolean;

function generate_decoder_tables(num_syms: uint; pCodesizes: puint8;
  pTables: PDecoderTables; table_bits: uint;
  const code_size_histo: Tcode_size_histogram;
  sym_freq_all_ones: Boolean): Boolean;

// Encoder side (needed later for the compressor).
function get_generate_huffman_codes_table_size: uint;
function generate_huffman_codes(pContext: Pointer; num_syms: uint;
  pFreq: puint16; pCodesizes: puint8;
  out max_code_size: uint; out total_freq_ret: uint;
  var code_size_hist: Tcode_size_histogram): Boolean;

implementation

const
  UINT_MAX = cUINT32_MAX;

// g_uint16_sequence[cMaxSupportedSyms] = {0,1,2,...,1023}.
// Built once at unit init rather than embedded as a 1024-entry literal.
var
  g_uint16_sequence: array[0..cMaxSupportedSyms-1] of uint16;

// --- math helpers (lzham_math.h subset) ------------------------------------

function math_minimum(a, b: uint): uint; inline;
begin
  if a < b then Result := a else Result := b;
end;

function math_maximum(a, b: uint): uint; inline;
begin
  if a > b then Result := a else Result := b;
end;

function math_is_power_of_2(x: uint32): Boolean; inline;
begin
  Result := (x <> 0) and ((x and (x - 1)) = 0);
end;

function math_next_pow2(v: uint32): uint32; inline;
begin
  Dec(v);
  v := v or (v shr 1);
  v := v or (v shr 2);
  v := v or (v shr 4);
  v := v or (v shr 8);
  v := v or (v shr 16);
  Result := v + 1;
end;

// total_bits: position of highest set bit + 1 (0 for 0). Used only in an
// assert in the reference; provided for completeness.
function math_total_bits(v: uint32): uint;
var
  n: uint;
begin
  n := 0;
  while v <> 0 do begin Inc(n); v := v shr 1; end;
  Result := n;
end;

// --- code_size_histogram ---------------------------------------------------

procedure Tcode_size_histogram.clear;
begin
  FillChar(m_num_codes, SizeOf(m_num_codes), 0);
end;

procedure Tcode_size_histogram.init(num_syms: uint; pCodesizes: puint8);
var
  p: puint8;
  i: uint;
  a, b, c, d: uint;
begin
  p := pCodesizes;
  i := num_syms shr 2;
  while i <> 0 do
  begin
    a := p[0]; b := p[1]; c := p[2]; d := p[3];
    Inc(m_num_codes[a]);
    Inc(m_num_codes[b]);
    Inc(m_num_codes[c]);
    Inc(m_num_codes[d]);
    Inc(p, 4);
    Dec(i);
  end;
  i := num_syms and 3;
  while i <> 0 do
  begin
    Inc(m_num_codes[p^]);
    Inc(p);
    Dec(i);
  end;
end;

procedure Tcode_size_histogram.init(code_size0, total_syms0, code_size1, total_syms1: uint);
begin
  Inc(m_num_codes[code_size0], total_syms0);
  Inc(m_num_codes[code_size1], total_syms1);
end;

function TDecoderTables.get_unshifted_max_code(len: uint): uint;
var
  k: uint;
begin
  // LZHAM_ASSERT((len>=1) and (len<=cMaxExpectedHuffCodeSize))
  k := m_max_codes[len - 1];
  if k = 0 then
    Result := UINT_MAX
  else
    Result := (k - 1) shr (16 - len);
end;

procedure DecoderTables_Init(var t: TDecoderTables);
begin
  FillChar(t, SizeOf(t), 0);
  t.m_lookup := nil;
  t.m_sorted_symbol_order := nil;
end;

procedure DecoderTables_Clear(var t: TDecoderTables);
begin
  if t.m_lookup <> nil then
  begin
    FreeMem(t.m_lookup);
    t.m_lookup := nil;
    t.m_cur_lookup_size := 0;
  end;
  if t.m_sorted_symbol_order <> nil then
  begin
    FreeMem(t.m_sorted_symbol_order);
    t.m_sorted_symbol_order := nil;
    t.m_cur_sorted_symbol_order_size := 0;
  end;
end;

// --- limit_max_code_size (lzham_prefix_coding.cpp) --------------------------

function limit_max_code_size(num_syms: uint; pCodesizes: puint8;
  max_code_size: uint): Boolean;
const
  cMaxEverCodeSize = 34;
var
  num_codes: array[0..cMaxEverCodeSize] of uint;
  next_sorted_ofs: array[0..cMaxEverCodeSize] of uint;
  new_codesizes: array[0..cMaxSupportedSyms-1] of uint8;
  should_limit: Boolean;
  i, cc, ofs, total, n, next_ofs, ppos: uint;
begin
  if (num_syms = 0) or (num_syms > cMaxSupportedSyms) or
     (max_code_size < 1) or (max_code_size > cMaxEverCodeSize) then
  begin
    Result := False; Exit;
  end;

  FillChar(num_codes, SizeOf(num_codes), 0);
  should_limit := False;

  for i := 0 to num_syms - 1 do
  begin
    cc := pCodesizes[i];
    Inc(num_codes[cc]);
    if cc > max_code_size then should_limit := True;
  end;

  if not should_limit then begin Result := True; Exit; end;

  ofs := 0;
  for i := 1 to cMaxEverCodeSize do
  begin
    next_sorted_ofs[i] := ofs;
    Inc(ofs, num_codes[i]);
  end;

  if (ofs < 2) or (ofs > cMaxSupportedSyms) then begin Result := True; Exit; end;

  if ofs > (uint32(1) shl max_code_size) then begin Result := False; Exit; end;

  for i := max_code_size + 1 to cMaxEverCodeSize do
    Inc(num_codes[max_code_size], num_codes[i]);

  total := 0;
  i := max_code_size;
  while i >= 1 do
  begin
    Inc(total, num_codes[i] shl (max_code_size - i));
    Dec(i);
  end;

  if total = (uint32(1) shl max_code_size) then begin Result := True; Exit; end;

  repeat
    Dec(num_codes[max_code_size]);
    i := max_code_size - 1;
    while i >= 1 do
    begin
      if num_codes[i] <> 0 then
      begin
        Dec(num_codes[i]);
        Inc(num_codes[i + 1], 2);
        Break;
      end;
      Dec(i);
    end;
    if i = 0 then begin Result := False; Exit; end;
    Dec(total);
  until total = (uint32(1) shl max_code_size);

  ppos := 0;
  for i := 1 to max_code_size do
  begin
    n := num_codes[i];
    if n <> 0 then
    begin
      FillChar(new_codesizes[ppos], n, uint8(i));
      Inc(ppos, n);
    end;
  end;

  for i := 0 to num_syms - 1 do
  begin
    cc := pCodesizes[i];
    if cc <> 0 then
    begin
      next_ofs := next_sorted_ofs[cc];
      next_sorted_ofs[cc] := next_ofs + 1;
      pCodesizes[i] := new_codesizes[next_ofs];
    end;
  end;

  Result := True;
end;

// --- generate_codes --------------------------------------------------------

function generate_codes(num_syms: uint; pCodesizes: puint8;
  pCodes: puint16): Boolean;
var
  num_codes: array[0..cMaxExpectedHuffCodeSize] of uint;
  next_code: array[0..cMaxExpectedHuffCodeSize] of uint;
  i, cc, code, t: uint;
begin
  FillChar(num_codes, SizeOf(num_codes), 0);
  for i := 0 to num_syms - 1 do
  begin
    cc := pCodesizes[i];
    Inc(num_codes[cc]);
  end;

  code := 0;
  next_code[0] := 0;
  for i := 1 to cMaxExpectedHuffCodeSize do
  begin
    next_code[i] := code;
    code := (code + num_codes[i]) shl 1;
  end;

  if code <> (uint32(1) shl (cMaxExpectedHuffCodeSize + 1)) then
  begin
    t := 0;
    for i := 1 to cMaxExpectedHuffCodeSize do
    begin
      Inc(t, num_codes[i]);
      if t > 1 then begin Result := False; Exit; end;
    end;
  end;

  for i := 0 to num_syms - 1 do
  begin
    cc := pCodesizes[i];
    pCodes[i] := uint16(next_code[cc]);
    Inc(next_code[cc]);
  end;

  Result := True;
end;

// --- generate_decoder_tables -----------------------------------------------

function generate_decoder_tables(num_syms: uint; pCodesizes: puint8;
  pTables: PDecoderTables; table_bits: uint;
  const code_size_histo: Tcode_size_histogram;
  sym_freq_all_ones: Boolean): Boolean;
var
  min_codes: array[0..cMaxExpectedHuffCodeSize-1] of uint;
  sorted_positions: array[0..cMaxExpectedHuffCodeSize] of uint;
  next_code, total_used_syms, max_code_size, min_code_size: uint;
  i, n, cc, sorted_pos: uint;
  table_size, codesize, fillsize, fillnum, min_code, max_code, val_ptr: uint;
  code, j, sym_index, tt: uint;
begin
  if (num_syms = 0) or (table_bits > cMaxTableBits) then
  begin
    Result := False; Exit;
  end;

  pTables^.m_num_syms := num_syms;

  next_code := 0;
  total_used_syms := 0;
  max_code_size := 0;
  min_code_size := UINT_MAX;

  for i := 1 to cMaxExpectedHuffCodeSize do
  begin
    n := code_size_histo.m_num_codes[i];
    if n = 0 then
      pTables^.m_max_codes[i - 1] := 0
    else
    begin
      min_code_size := math_minimum(min_code_size, i);
      max_code_size := math_maximum(max_code_size, i);

      min_codes[i - 1] := next_code;

      pTables^.m_max_codes[i - 1] := next_code + n - 1;
      pTables^.m_max_codes[i - 1] :=
        1 + ((pTables^.m_max_codes[i - 1] shl (16 - i)) or ((uint32(1) shl (16 - i)) - 1));

      pTables^.m_val_ptrs[i - 1] := int32(total_used_syms);

      sorted_positions[i] := total_used_syms;

      Inc(next_code, n);
      Inc(total_used_syms, n);
    end;
    next_code := next_code shl 1;
  end;

  pTables^.m_total_used_syms := total_used_syms;

  if total_used_syms > pTables^.m_cur_sorted_symbol_order_size then
  begin
    pTables^.m_cur_sorted_symbol_order_size := total_used_syms;

    if not math_is_power_of_2(total_used_syms) then
      pTables^.m_cur_sorted_symbol_order_size :=
        math_minimum(num_syms, math_next_pow2(total_used_syms));

    if pTables^.m_sorted_symbol_order <> nil then
    begin
      FreeMem(pTables^.m_sorted_symbol_order);
      pTables^.m_sorted_symbol_order := nil;
    end;

    GetMem(pTables^.m_sorted_symbol_order,
      pTables^.m_cur_sorted_symbol_order_size * SizeOf(uint16));
    if pTables^.m_sorted_symbol_order = nil then begin Result := False; Exit; end;
  end;

  pTables^.m_min_code_size := uint8(min_code_size);
  pTables^.m_max_code_size := uint8(max_code_size);

  if sym_freq_all_ones then
  begin
    if min_code_size = max_code_size then
    begin
      Move(g_uint16_sequence[0], pTables^.m_sorted_symbol_order[0],
        num_syms * SizeOf(uint16));
    end
    else
    begin
      // (min_code_size+1)==max_code_size in this branch (asserted in ref)
      Move(g_uint16_sequence[0],
        pTables^.m_sorted_symbol_order[sorted_positions[max_code_size]],
        code_size_histo.m_num_codes[max_code_size] * SizeOf(uint16));

      Move(g_uint16_sequence[code_size_histo.m_num_codes[max_code_size]],
        pTables^.m_sorted_symbol_order[sorted_positions[min_code_size]],
        code_size_histo.m_num_codes[min_code_size] * SizeOf(uint16));
    end;
  end
  else
  begin
    for i := 0 to num_syms - 1 do
    begin
      cc := pCodesizes[i];
      sorted_pos := sorted_positions[cc];
      Inc(sorted_positions[cc]);
      pTables^.m_sorted_symbol_order[sorted_pos] := uint16(i);
    end;
  end;

  if table_bits <= pTables^.m_min_code_size then
    table_bits := 0;
  pTables^.m_table_bits := table_bits;

  if table_bits <> 0 then
  begin
    table_size := uint32(1) shl table_bits;
    if table_size > pTables^.m_cur_lookup_size then
    begin
      pTables^.m_cur_lookup_size := table_size;
      if pTables^.m_lookup <> nil then
      begin
        FreeMem(pTables^.m_lookup);
        pTables^.m_lookup := nil;
      end;
      GetMem(pTables^.m_lookup, table_size * SizeOf(uint32));
      if pTables^.m_lookup = nil then begin Result := False; Exit; end;
    end;

    FillChar(pTables^.m_lookup^, SizeOf(uint32) * (uint32(1) shl table_bits), $FF);

    for codesize := 1 to table_bits do
    begin
      if code_size_histo.m_num_codes[codesize] = 0 then Continue;

      fillsize := table_bits - codesize;
      fillnum  := uint32(1) shl fillsize;

      min_code := min_codes[codesize - 1];
      max_code := pTables^.get_unshifted_max_code(codesize);
      val_ptr  := uint(pTables^.m_val_ptrs[codesize - 1]);

      code := min_code;
      while code <= max_code do
      begin
        sym_index := pTables^.m_sorted_symbol_order[val_ptr + code - min_code];
        j := 0;
        while j < fillnum do
        begin
          tt := j + (code shl fillsize);
          pTables^.m_lookup[tt] := sym_index or (codesize shl 16);
          Inc(j);
        end;
        Inc(code);
      end;
    end;
  end;

  for i := 0 to cMaxExpectedHuffCodeSize - 1 do
    pTables^.m_val_ptrs[i] := pTables^.m_val_ptrs[i] - int32(min_codes[i]);

  pTables^.m_table_max_code := 0;
  pTables^.m_decode_start_code_size := pTables^.m_min_code_size;

  if table_bits <> 0 then
  begin
    i := table_bits;
    while i >= 1 do
    begin
      if code_size_histo.m_num_codes[i] <> 0 then
      begin
        pTables^.m_table_max_code := pTables^.m_max_codes[i - 1];
        Break;
      end;
      Dec(i);
    end;
    if i >= 1 then
    begin
      pTables^.m_decode_start_code_size := table_bits + 1;
      for i := table_bits + 1 to max_code_size do
      begin
        if code_size_histo.m_num_codes[i] <> 0 then
        begin
          pTables^.m_decode_start_code_size := i;
          Break;
        end;
      end;
    end;
  end;

  pTables^.m_max_codes[cMaxExpectedHuffCodeSize] := UINT_MAX;
  pTables^.m_val_ptrs[cMaxExpectedHuffCodeSize] := $FFFFF;

  pTables^.m_table_shift := 32 - pTables^.m_table_bits;

  Result := True;
end;

// --- Huffman code generation (encoder side) --------------------------------

type
  Tsym_freq = record
    m_freq:  uint;
    m_left:  uint16;
    m_right: uint16;
  end;
  Psym_freq = ^Tsym_freq;

  Thuffman_work_tables = record
    // syms0/syms1 sized [cHuffmanMaxSupportedSyms + 1 + cMaxInternalNodes]
    syms0: array[0..(2*cHuffmanMaxSupportedSyms)] of Tsym_freq;
    syms1: array[0..(2*cHuffmanMaxSupportedSyms)] of Tsym_freq;
    queue: array[0..cHuffmanMaxSupportedSyms-1] of uint16;
  end;
  Phuffman_work_tables = ^Thuffman_work_tables;

function get_generate_huffman_codes_table_size: uint;
begin
  Result := SizeOf(Thuffman_work_tables);
end;

function radix_sort_syms(num_syms: uint; syms0, syms1: Psym_freq): Psym_freq;
const
  cMaxPasses = 2;
var
  hist: array[0..256*cMaxPasses-1] of uint;
  offsets: array[0..255] of uint;
  pCur, pNew, p, q, t: Psym_freq;
  total_passes, pass, cur_ofs, i, pass_shift: uint;
  freq0, freq1, c0, c1, cval, dst0, dst1: uint;
  half2: uint;
begin
  FillChar(hist, SizeOf(hist), 0);

  half2 := (num_syms shr 1) * 2;
  p := syms0;
  q := syms0 + half2;
  while p <> q do
  begin
    freq0 := p[0].m_freq;
    freq1 := p[1].m_freq;
    Inc(hist[freq0 and $FF]);
    Inc(hist[256 + ((freq0 shr 8) and $FF)]);
    Inc(hist[freq1 and $FF]);
    Inc(hist[256 + ((freq1 shr 8) and $FF)]);
    Inc(p, 2);
  end;
  if (num_syms and 1) <> 0 then
  begin
    freq0 := p^.m_freq;
    Inc(hist[freq0 and $FF]);
    Inc(hist[256 + ((freq0 shr 8) and $FF)]);
  end;

  pCur := syms0;
  pNew := syms1;

  if hist[256] = num_syms then total_passes := 1 else total_passes := cMaxPasses;

  for pass := 0 to total_passes - 1 do
  begin
    cur_ofs := 0;
    i := 0;
    while i < 256 do
    begin
      offsets[i]   := cur_ofs; Inc(cur_ofs, hist[(pass shl 8) + i]);
      offsets[i+1] := cur_ofs; Inc(cur_ofs, hist[(pass shl 8) + i + 1]);
      Inc(i, 2);
    end;

    pass_shift := pass shl 3;

    p := pCur;
    q := pCur + half2;
    while p <> q do
    begin
      c0 := p[0].m_freq;
      c1 := p[1].m_freq;
      if pass <> 0 then begin c0 := c0 shr 8; c1 := c1 shr 8; end;
      c0 := c0 and $FF;
      c1 := c1 and $FF;
      if c0 = c1 then
      begin
        dst0 := offsets[c0];
        offsets[c0] := dst0 + 2;
        pNew[dst0]   := p[0];
        pNew[dst0+1] := p[1];
      end
      else
      begin
        dst0 := offsets[c0]; Inc(offsets[c0]);
        dst1 := offsets[c1]; Inc(offsets[c1]);
        pNew[dst0] := p[0];
        pNew[dst1] := p[1];
      end;
      Inc(p, 2);
    end;

    if (num_syms and 1) <> 0 then
    begin
      cval := (p^.m_freq shr pass_shift) and $FF;
      dst0 := offsets[cval];
      offsets[cval] := dst0 + 1;
      pNew[dst0] := p^;
    end;

    t := pCur; pCur := pNew; pNew := t;
  end;

  Result := pCur;
end;

procedure calculate_minimum_redundancy(var A: array of int32; n: int32);
var
  root, leaf, next, avbl, used, dpth: int32;
begin
  if n = 0 then Exit;
  if n = 1 then begin A[0] := 0; Exit; end;

  A[0] := A[0] + A[1]; root := 0; leaf := 2;
  next := 1;
  while next < n - 1 do
  begin
    if (leaf >= n) or (A[root] < A[leaf]) then
    begin
      A[next] := A[root]; A[root] := next; Inc(root);
    end
    else
    begin
      A[next] := A[leaf]; Inc(leaf);
    end;

    if (leaf >= n) or ((root < next) and (A[root] < A[leaf])) then
    begin
      A[next] := A[next] + A[root]; A[root] := next; Inc(root);
    end
    else
    begin
      A[next] := A[next] + A[leaf]; Inc(leaf);
    end;
    Inc(next);
  end;

  A[n-2] := 0;
  next := n - 3;
  while next >= 0 do
  begin
    A[next] := A[A[next]] + 1;
    Dec(next);
  end;

  avbl := 1; used := 0; dpth := 0; root := n - 2; next := n - 1;
  while avbl > 0 do
  begin
    while (root >= 0) and (A[root] = dpth) do
    begin
      Inc(used); Dec(root);
    end;
    while avbl > used do
    begin
      A[next] := dpth; Dec(next); Dec(avbl);
    end;
    avbl := 2 * used; Inc(dpth); used := 0;
  end;
end;

function generate_huffman_codes(pContext: Pointer; num_syms: uint;
  pFreq: puint16; pCodesizes: puint8;
  out max_code_size: uint; out total_freq_ret: uint;
  var code_size_hist: Tcode_size_histogram): Boolean;
var
  state: Phuffman_work_tables;
  max_freq, total_freq, num_used_syms, i, freq, max_len, len: uint;
  syms: Psym_freq;
  x: array[0..cHuffmanMaxSupportedSyms-1] of int32;
begin
  if (num_syms = 0) or (num_syms > cHuffmanMaxSupportedSyms) then
  begin
    Result := False; Exit;
  end;

  state := Phuffman_work_tables(pContext);

  max_freq := 0;
  total_freq := 0;
  num_used_syms := 0;

  for i := 0 to num_syms - 1 do
  begin
    freq := pFreq[i];
    if freq = 0 then
      pCodesizes[i] := 0
    else
    begin
      Inc(total_freq, freq);
      max_freq := math_maximum(max_freq, freq);
      state^.syms0[num_used_syms].m_left  := uint16(i);
      state^.syms0[num_used_syms].m_right := cUINT16_MAX;
      state^.syms0[num_used_syms].m_freq  := freq;
      Inc(num_used_syms);
    end;
  end;

  total_freq_ret := total_freq;

  if num_used_syms = 1 then
  begin
    pCodesizes[state^.syms0[0].m_left] := 1;
    max_code_size := 1;
    Result := True; Exit;
  end;

  syms := radix_sort_syms(num_used_syms, @state^.syms0[0], @state^.syms1[0]);

  for i := 0 to num_used_syms - 1 do
    x[i] := int32(syms[i].m_freq);

  calculate_minimum_redundancy(x, int32(num_used_syms));

  max_len := 0;
  for i := 0 to num_used_syms - 1 do
  begin
    len := uint(x[i]);
    max_len := math_maximum(len, max_len);
    Inc(code_size_hist.m_num_codes[math_minimum(len, cMaxUnlimitedHuffCodeSize)]);
    pCodesizes[syms[i].m_left] := uint8(len);
  end;
  max_code_size := max_len;

  Result := True;
end;

var
  seq_i: Integer;
initialization
  for seq_i := 0 to cMaxSupportedSyms - 1 do
    g_uint16_sequence[seq_i] := uint16(seq_i);
end.
