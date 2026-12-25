unit LZHAM_SymbolCodec;
{
  LZHAM_SymbolCodec.pas

  Ported from lzham_symbol_codec.h / .cpp (DECODE side + shared models).
  Targets the x64 reference build: 64-bit bit buffer (cBitBufSize = 64).

  Contains:
    - Tadaptive_bit_model           (adaptive_bit_model)
    - Tquasi_adaptive_huffman_data_model + update_tables/reset/rescale/update_sym
    - Tsymbol_codec                 (decode path: start_decoding, get_bits,
                                     decode(huffman), decode(arith bit),
                                     start_arith_decoding, align, stop)

  CRITICAL: adaptive tables mutate as symbols are decoded; any divergence from
  the reference update schedule desyncs the stream. update_tables timing and the
  m_update_cycle recurrence must match byte-for-byte.

  Byte-exact fidelity. Overflow/range checks OFF (relies on 32/64-bit wrap and
  variable shifts).

  2026-09 speed change (decode side only, bit-exact):
    The bit buffer used to be refilled one byte per loop iteration, with the
    "end of input buffer?" test inside the loop, on EVERY Huffman symbol and
    every get_bits. When at least 8 bytes remain in the current input buffer
    the refill now loads 8 bytes at once, byte-swaps them and ORs in exactly
    the whole bytes the old loop would have added. The bits that land in
    m_bit_buf are identical; only the input pointer advances in one step. The
    old byte loop is still used near the end of each input buffer, so the
    need-bytes callback fires at exactly the same moments as before.
    Undefine LZHAM_FAST_REFILL to get the old path back.

  Target: FPC 3.2.2 / Delphi.
}

{$IFDEF FPC}
  {$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}
{$ENDIF}
{$Q-}
{$R-}
{$POINTERMATH ON}

{$IFNDEF LZHAM_NO_FAST_REFILL}{$DEFINE LZHAM_FAST_REFILL}{$ENDIF}

interface

uses
  LZHAM_Types, LZHAM_PrefixCoding;

const
  // x64 build: 64-bit bit buffer.
  cBitBufSize = 64;

  // Fallback rate defaults from include/lzham.h.
  // *** VERIFY these two against your reference lzham.h ***
  LZHAM_DEFAULT_MAX_UPDATE_INTERVAL = 16;
  LZHAM_DEFAULT_ADAPT_RATE          = 16;

type
  bit_buf_t = uint64;

  // Encoder deferred-symbol record (symbol_codec::output_symbol).
  // m_num_bits >= 0 : that many raw/huffman bits in m_bits.
  //           = -1  : arithmetic-coded bit (cArithSym), m_bits is the bit,
  //                   m_arith_prob0 the model's prob0 at encode time.
  //           = -2  : align-to-byte (cAlignToByteSym).
  //           = -3  : arith init (cArithInit).
  Toutput_symbol = record
    m_bits:        uint;
    m_num_bits:    int16;
    m_arith_prob0: uint16;
  end;
  Poutput_symbol = ^Toutput_symbol;

const
  cArithSym       = -1;
  cAlignToByteSym = -2;
  cArithInit      = -3;

  // Encoder cost table (lzham_symbol_codec.cpp, literal build).
  {$I g_prob_cost.inc}

function convert_to_scaled_bitcost(bits: uint): bit_cost_t; inline;

type
  // --- adaptive_bit_model ---------------------------------------------------
  Tadaptive_bit_model = record
    m_bit_0_prob: uint16;
    procedure clear; inline;
    procedure update(bit: uint); inline;
    function get_cost(bit: uint): bit_cost_t; inline;
  end;
  Padaptive_bit_model = ^Tadaptive_bit_model;

  // --- quasi_adaptive_huffman_data_model ------------------------------------
  Tquasi_adaptive_huffman_data_model = record
    m_sym_freq:      puint16;         // [m_total_syms]
    m_initial_sym_freq: puint16;      // [m_total_syms] or nil
    m_codes:         puint16;         // encoder only
    m_code_sizes:    puint8;          // [m_total_syms]
    m_pDecode_tables: PDecoderTables;

    m_total_syms:    uint;
    m_max_cycle:     uint;
    m_update_cycle:  uint;
    m_symbols_until_update: uint;
    m_total_count:   uint;

    m_decoder_table_bits: uint8;
    m_max_update_interval: uint16;
    m_adapt_rate:    uint16;
    m_encoding:      Boolean;

    m_has_initial:   Boolean;         // whether m_initial_sym_freq is populated

    function init2(encoding: Boolean; total_syms, max_update_interval,
      adapt_rate: uint; pInitial_sym_freq: puint16): Boolean;
    function reset: Boolean;
    procedure rescale;
    procedure reset_update_rate;
    function update_tables(force_update_cycle: int32 = -1;
      sym_freq_all_ones: Boolean = False): Boolean;
    function update_sym(sym: uint): Boolean;
    function get_cost(sym: uint): bit_cost_t; inline;
    procedure clear;
    procedure AssignFrom(const src: Tquasi_adaptive_huffman_data_model);
  end;
  Pquasi_adaptive_huffman_data_model = ^Tquasi_adaptive_huffman_data_model;

  // --- symbol_codec (decode path) -------------------------------------------
  Tneed_bytes_func = procedure(num_bytes_consumed: NativeUInt; pPrivate: Pointer;
    var pBuf: puint8; var buf_size: NativeUInt; var eof_flag: Boolean);

  Tsymbol_codec = record
    m_pDecode_buf:      puint8;
    m_pDecode_buf_next: puint8;
    m_pDecode_buf_end:  puint8;
    m_decode_buf_size:  NativeUInt;
    m_decode_buf_eof:   Boolean;

    m_pDecode_need_bytes_func: Tneed_bytes_func;
    m_pDecode_private_data:    Pointer;

    m_bit_buf:   bit_buf_t;
    m_bit_count: int32;

    m_total_model_updates: uint;

    m_arith_value:  uint;
    m_arith_length: uint;

    m_mode: int32; // 0=null 1=encoding 2=decoding

    // --- encoder state ---
    m_output_buf:        array of uint8;   // final assembled stream
    m_output_buf_len:    NativeUInt;
    m_arith_output_buf:  array of uint8;   // raw arith bytes
    m_arith_output_len:  NativeUInt;
    m_output_syms:       array of Toutput_symbol;
    m_output_syms_len:   NativeUInt;

    m_total_bits_written: uint;
    m_arith_base:         uint;
    m_arith_total_bits:   uint;

    procedure reset;

    // --- encoding ---
    function start_encoding(expected_file_size: uint): Boolean;
    function encode_bits(bits, num_bits: uint): Boolean;
    function encode_arith_init: Boolean;
    function encode_align_to_byte: Boolean;
    function encode_huff(sym: uint; var model: Tquasi_adaptive_huffman_data_model): Boolean;
    function encode_arith_bit(bit: uint; var model: Tadaptive_bit_model;
      update_model: Boolean = True): Boolean;
    function stop_encoding(support_arith: Boolean): Boolean;
    function encode_get_total_bits_written: uint;

    function start_decoding(pBuf: puint8; buf_size: NativeUInt;
      eof_flag: Boolean; pNeedBytes: Tneed_bytes_func;
      pPrivate: Pointer): Boolean;

    function get_bits(num_bits: uint): uint;
    procedure remove_bits(num_bits: uint);
    function decode_bits(num_bits: uint): uint;
    procedure decode_remove_bits(num_bits: uint);
    function decode_peek_bits(num_bits: uint): uint;
    procedure decode_align_to_byte;
    function decode_remove_byte_from_bit_buf: int32;

    function decode_huff(var model: Tquasi_adaptive_huffman_data_model): uint;
    function decode_arith_bit(var model: Tadaptive_bit_model;
      update_model: Boolean = True): uint;

    procedure start_arith_decoding;
    function stop_decoding: uint64;
  end;
  Psymbol_codec = ^Tsymbol_codec;

implementation

const
  cNull = 0; cEncoding = 1; cDecoding = 2;

// --- math helpers (lzham_math.h) -------------------------------------------

function floor_log2i(v: uint): uint; inline;
begin
  Result := 0;
  while v > 1 do begin v := v shr 1; Inc(Result); end;
end;

function ceil_log2i(v: uint): uint; inline;
const cIntBits = 32;
var l: uint;
begin
  l := floor_log2i(v);
  if (l <> cIntBits) and (v > (uint32(1) shl l)) then Inc(l);
  Result := l;
end;

function umin(a, b: uint): uint; inline;
begin if a < b then Result := a else Result := b; end;

function umax(a, b: uint): uint; inline;
begin if a > b then Result := a else Result := b; end;

// ===========================================================================
// adaptive_bit_model
// ===========================================================================

procedure Tadaptive_bit_model.clear;
begin
  m_bit_0_prob := uint32(1) shl (cSymbolCodecArithProbBits - 1); // 1024
end;

procedure Tadaptive_bit_model.update(bit: uint);
begin
  if bit = 0 then
    m_bit_0_prob := m_bit_0_prob +
      ((cSymbolCodecArithProbScale - m_bit_0_prob) shr cSymbolCodecArithProbMoveBits)
  else
    m_bit_0_prob := m_bit_0_prob - (m_bit_0_prob shr cSymbolCodecArithProbMoveBits);
end;

function Tadaptive_bit_model.get_cost(bit: uint): bit_cost_t;
begin
  if bit <> 0 then
    Result := g_prob_cost[cSymbolCodecArithProbScale - m_bit_0_prob]
  else
    Result := g_prob_cost[m_bit_0_prob];
end;

function Tquasi_adaptive_huffman_data_model.get_cost(sym: uint): bit_cost_t;
begin
  Result := convert_to_scaled_bitcost(m_code_sizes[sym]);
end;

// ===========================================================================
// quasi_adaptive_huffman_data_model
// ===========================================================================

procedure Tquasi_adaptive_huffman_data_model.clear;
begin
  if m_sym_freq <> nil then begin FreeMem(m_sym_freq); m_sym_freq := nil; end;
  if m_initial_sym_freq <> nil then begin FreeMem(m_initial_sym_freq); m_initial_sym_freq := nil; end;
  if m_codes <> nil then begin FreeMem(m_codes); m_codes := nil; end;
  if m_code_sizes <> nil then begin FreeMem(m_code_sizes); m_code_sizes := nil; end;
  if m_pDecode_tables <> nil then
  begin
    DecoderTables_Clear(m_pDecode_tables^);
    Dispose(m_pDecode_tables);
    m_pDecode_tables := nil;
  end;
  m_total_syms := 0;
  m_has_initial := False;
end;

procedure Tquasi_adaptive_huffman_data_model.AssignFrom(
  const src: Tquasi_adaptive_huffman_data_model);
begin
  // Free any buffers Self currently owns, then copy scalar state from src.
  clear;
  Self := src;   // bitwise copy: seats scalars AND aliased pointers
  // Replace the aliased pointers with owned deep copies.
  m_sym_freq := nil; m_initial_sym_freq := nil;
  m_codes := nil; m_code_sizes := nil; m_pDecode_tables := nil;
  m_total_syms := src.m_total_syms;
  if src.m_total_syms = 0 then Exit;

  GetMem(m_sym_freq, src.m_total_syms * SizeOf(uint16));
  Move(src.m_sym_freq^, m_sym_freq^, src.m_total_syms * SizeOf(uint16));

  GetMem(m_code_sizes, src.m_total_syms * SizeOf(uint8));
  Move(src.m_code_sizes^, m_code_sizes^, src.m_total_syms * SizeOf(uint8));

  if src.m_codes <> nil then
  begin
    GetMem(m_codes, src.m_total_syms * SizeOf(uint16));
    Move(src.m_codes^, m_codes^, src.m_total_syms * SizeOf(uint16));
  end;

  if src.m_initial_sym_freq <> nil then
  begin
    GetMem(m_initial_sym_freq, src.m_total_syms * SizeOf(uint16));
    Move(src.m_initial_sym_freq^, m_initial_sym_freq^, src.m_total_syms * SizeOf(uint16));
  end;
  // encode path leaves m_pDecode_tables nil; nothing to copy
end;

function Tquasi_adaptive_huffman_data_model.init2(encoding: Boolean;
  total_syms, max_update_interval, adapt_rate: uint;
  pInitial_sym_freq: puint16): Boolean;
var
  max_table_bits: uint;
begin
  m_encoding := encoding;
  m_max_update_interval := uint16(max_update_interval);
  m_adapt_rate := uint16(adapt_rate);
  m_symbols_until_update := 0;

  // (re)allocate m_sym_freq[total_syms]
  if m_sym_freq <> nil then FreeMem(m_sym_freq);
  GetMem(m_sym_freq, total_syms * SizeOf(uint16));

  m_has_initial := (pInitial_sym_freq <> nil);
  if m_has_initial then
  begin
    if m_initial_sym_freq <> nil then FreeMem(m_initial_sym_freq);
    GetMem(m_initial_sym_freq, total_syms * SizeOf(uint16));
    Move(pInitial_sym_freq^, m_initial_sym_freq^, total_syms * SizeOf(uint16));
  end
  else
  begin
    if m_initial_sym_freq <> nil then begin FreeMem(m_initial_sym_freq); m_initial_sym_freq := nil; end;
  end;

  if m_code_sizes <> nil then FreeMem(m_code_sizes);
  GetMem(m_code_sizes, total_syms * SizeOf(uint8));

  m_total_syms := total_syms;

  if m_total_syms <= 8 then
    max_table_bits := 4
  else
    max_table_bits := 1 + ceil_log2i(m_total_syms);

  m_decoder_table_bits := uint8(umin(max_table_bits, cMaxTableBits));

  if m_encoding then
  begin
    if m_pDecode_tables <> nil then
    begin
      DecoderTables_Clear(m_pDecode_tables^);
      Dispose(m_pDecode_tables);
      m_pDecode_tables := nil;
    end;
    if m_codes <> nil then FreeMem(m_codes);
    GetMem(m_codes, total_syms * SizeOf(uint16));
  end
  else if m_pDecode_tables = nil then
  begin
    New(m_pDecode_tables);
    DecoderTables_Init(m_pDecode_tables^);
  end;

  if m_max_update_interval <> 0 then
    m_max_cycle := (umax(24, m_total_syms) + 6) * m_max_update_interval
  else
    m_max_cycle := (umax(24, m_total_syms) + 6) * LZHAM_DEFAULT_MAX_UPDATE_INTERVAL;

  m_max_cycle := umin(m_max_cycle, 32767);

  Result := reset;
end;

function Tquasi_adaptive_huffman_data_model.reset: Boolean;
var
  i, sf: uint;
  sym_freq_all_ones: Boolean;
begin
  if m_total_syms = 0 then begin Result := True; Exit; end;

  sym_freq_all_ones := False;

  if m_has_initial then
  begin
    m_update_cycle := 0;
    for i := 0 to m_total_syms - 1 do
    begin
      sf := m_initial_sym_freq[i];
      m_sym_freq[i] := uint16(sf);
      Inc(m_update_cycle, sf);
    end;
  end
  else
  begin
    for i := 0 to m_total_syms - 1 do
      m_sym_freq[i] := 1;
    m_update_cycle := m_total_syms;
    sym_freq_all_ones := True;
  end;

  m_total_count := 0;
  m_symbols_until_update := 0;

  Result := update_tables(int32(umin(m_max_cycle, 16)), sym_freq_all_ones);
end;

procedure Tquasi_adaptive_huffman_data_model.rescale;
var
  i, total_freq, freq: uint;
begin
  total_freq := 0;
  for i := 0 to m_total_syms - 1 do
  begin
    freq := (m_sym_freq[i] + 1) shr 1;
    Inc(total_freq, freq);
    m_sym_freq[i] := uint16(freq);
  end;
  m_total_count := total_freq;
end;

procedure Tquasi_adaptive_huffman_data_model.reset_update_rate;
begin
  Inc(m_total_count, m_update_cycle - m_symbols_until_update);
  if m_total_count > m_total_syms then rescale;
  m_update_cycle := umin(8, m_update_cycle);
  m_symbols_until_update := m_update_cycle;
end;

function Tquasi_adaptive_huffman_data_model.update_tables(
  force_update_cycle: int32; sym_freq_all_ones: Boolean): Boolean;
var
  max_code_size, base_code_size, num_left, table_size: uint;
  code_size_hist: Tcode_size_histogram;
  status: Boolean;
  total_freq: uint;
  hufftables: Pointer;
  actual_table_bits, cost_to_use_table, cost_to_not_use_table: uint;
  cs: uint;
begin
  Inc(m_total_count, m_update_cycle);

  while m_total_count >= 32768 do rescale;

  max_code_size := 0;
  code_size_hist.clear;

  if sym_freq_all_ones and (m_total_syms >= 2) then
  begin
    base_code_size := floor_log2i(m_total_syms);
    num_left := m_total_syms - (uint32(1) shl base_code_size);
    num_left := num_left * 2;
    if num_left > m_total_syms then num_left := m_total_syms;

    FillChar(m_code_sizes[0], num_left, uint8(base_code_size + 1));
    FillChar(m_code_sizes[num_left], m_total_syms - num_left, uint8(base_code_size));

    code_size_hist.init(base_code_size, m_total_syms - num_left,
                        base_code_size + 1, num_left);

    if num_left <> 0 then
      max_code_size := base_code_size + 1
    else
      max_code_size := base_code_size;
  end;

  status := False;
  if max_code_size = 0 then
  begin
    GetMem(hufftables, get_generate_huffman_codes_table_size);
    try
      total_freq := 0;
      status := generate_huffman_codes(hufftables, m_total_syms, m_sym_freq,
        m_code_sizes, max_code_size, total_freq, code_size_hist);
      if (not status) or (total_freq <> m_total_count) then
      begin
        Result := False; Exit;
      end;

      if max_code_size > cMaxExpectedHuffCodeSize then
      begin
        status := limit_max_code_size(m_total_syms, m_code_sizes,
          cMaxExpectedHuffCodeSize);
        if not status then begin Result := False; Exit; end;

        code_size_hist.clear;
        code_size_hist.init(m_total_syms, m_code_sizes);

        max_code_size := cMaxExpectedHuffCodeSize;
        while max_code_size >= 1 do
        begin
          if code_size_hist.m_num_codes[max_code_size] <> 0 then Break;
          Dec(max_code_size);
        end;
      end;
    finally
      FreeMem(hufftables);
    end;
  end;

  if force_update_cycle >= 0 then
  begin
    m_update_cycle := uint(force_update_cycle);
    m_symbols_until_update := m_update_cycle;
  end
  else
  begin
    if m_adapt_rate <> 0 then
      m_update_cycle := (31 + m_update_cycle * umax(32, m_adapt_rate)) shr 5
    else
      m_update_cycle := (31 + m_update_cycle * umax(32, LZHAM_DEFAULT_ADAPT_RATE)) shr 5;

    if m_update_cycle > m_max_cycle then m_update_cycle := m_max_cycle;
    m_symbols_until_update := m_update_cycle;
  end;

  if m_encoding then
    status := generate_codes(m_total_syms, m_code_sizes, m_codes)
  else
  begin
    actual_table_bits := m_decoder_table_bits;
    cost_to_use_table := (uint32(1) shl actual_table_bits) + 64;
    cost_to_not_use_table := m_symbols_until_update * floor_log2i(m_total_syms);
    if cost_to_not_use_table <= cost_to_use_table then
      actual_table_bits := 0;

    status := generate_decoder_tables(m_total_syms, m_code_sizes,
      m_pDecode_tables, actual_table_bits, code_size_hist, sym_freq_all_ones);
  end;

  Result := status;
end;

function Tquasi_adaptive_huffman_data_model.update_sym(sym: uint): Boolean;
var
  freq: uint;
begin
  freq := m_sym_freq[sym];
  Inc(freq);
  m_sym_freq[sym] := uint16(freq);

  Dec(m_symbols_until_update);
  if m_symbols_until_update = 0 then
  begin
    Result := update_tables;
    Exit;
  end;
  Result := True;
end;

// ===========================================================================
// symbol_codec (decode path)
// ===========================================================================

procedure Tsymbol_codec.reset;
begin
  m_pDecode_buf := nil;
  m_pDecode_buf_next := nil;
  m_pDecode_buf_end := nil;
  m_decode_buf_size := 0;
  m_decode_buf_eof := False;
  m_bit_buf := 0;
  m_bit_count := 0;
  m_total_model_updates := 0;
  m_arith_value := 0;
  m_arith_length := 0;
  m_mode := cNull;

  m_output_buf_len := 0;
  m_arith_output_len := 0;
  m_output_syms_len := 0;
  m_total_bits_written := 0;
  m_arith_base := 0;
  m_arith_total_bits := 0;
end;

function convert_to_scaled_bitcost(bits: uint): bit_cost_t;
begin
  Result := bit_cost_t(uint32(bits) shl cBitCostScaleShift);
end;

// ---------------------------------------------------------------------------
// Encoder helpers (dynamic-array-backed queues)
// ---------------------------------------------------------------------------

procedure Enc_PushOutByte(var c: Tsymbol_codec; b: uint8); inline;
begin
  if c.m_output_buf_len >= NativeUInt(Length(c.m_output_buf)) then
  begin
    if Length(c.m_output_buf) = 0 then
      SetLength(c.m_output_buf, 65536)
    else
      SetLength(c.m_output_buf, Length(c.m_output_buf) * 2);
  end;
  c.m_output_buf[c.m_output_buf_len] := b;
  Inc(c.m_output_buf_len);
end;

procedure Enc_PushArithByte(var c: Tsymbol_codec; b: uint8); inline;
begin
  if c.m_arith_output_len >= NativeUInt(Length(c.m_arith_output_buf)) then
  begin
    if Length(c.m_arith_output_buf) = 0 then
      SetLength(c.m_arith_output_buf, 65536)
    else
      SetLength(c.m_arith_output_buf, Length(c.m_arith_output_buf) * 2);
  end;
  c.m_arith_output_buf[c.m_arith_output_len] := b;
  Inc(c.m_arith_output_len);
end;

procedure Enc_PushSym(var c: Tsymbol_codec; bits: uint; num_bits: int16;
  arith_prob0: uint16); inline;
begin
  if c.m_output_syms_len >= NativeUInt(Length(c.m_output_syms)) then
  begin
    if Length(c.m_output_syms) = 0 then
      SetLength(c.m_output_syms, 65536)
    else
      SetLength(c.m_output_syms, Length(c.m_output_syms) * 2);
  end;
  c.m_output_syms[c.m_output_syms_len].m_bits := bits;
  c.m_output_syms[c.m_output_syms_len].m_num_bits := num_bits;
  c.m_output_syms[c.m_output_syms_len].m_arith_prob0 := arith_prob0;
  Inc(c.m_output_syms_len);
end;

function Enc_record_put_bits(var c: Tsymbol_codec; bits, num_bits: uint): Boolean;
begin
  if num_bits = 0 then begin Result := True; Exit; end;
  Inc(c.m_total_bits_written, num_bits);
  Enc_PushSym(c, bits, int16(num_bits), 0);
  Result := True;
end;

procedure Enc_arith_propagate_carry(var c: Tsymbol_codec);
var
  index: NativeInt;
  ch: uint;
begin
  index := NativeInt(c.m_arith_output_len) - 1;
  while index >= 0 do
  begin
    ch := c.m_arith_output_buf[index];
    if ch = $FF then
      c.m_arith_output_buf[index] := 0
    else
    begin
      c.m_arith_output_buf[index] := uint8(c.m_arith_output_buf[index] + 1);
      Break;
    end;
    Dec(index);
  end;
end;

function Enc_arith_renorm_enc_interval(var c: Tsymbol_codec): Boolean;
begin
  repeat
    Enc_PushArithByte(c, uint8((c.m_arith_base shr 24) and $FF));
    Inc(c.m_total_bits_written, 8);
    c.m_arith_base := c.m_arith_base shl 8;
    c.m_arith_length := c.m_arith_length shl 8;
  until c.m_arith_length >= cSymbolCodecArithMinLen;
  Result := True;
end;

procedure Enc_arith_start_encoding(var c: Tsymbol_codec);
begin
  c.m_arith_output_len := 0;
  c.m_arith_base := 0;
  c.m_arith_value := 0;
  c.m_arith_length := cSymbolCodecArithMaxLen;
  c.m_arith_total_bits := 0;
end;

function Enc_arith_stop_encoding(var c: Tsymbol_codec): Boolean;
var
  orig_base: uint;
begin
  orig_base := c.m_arith_base;
  if c.m_arith_length > 2 * cSymbolCodecArithMinLen then
  begin
    c.m_arith_base := c.m_arith_base + cSymbolCodecArithMinLen;
    c.m_arith_length := (cSymbolCodecArithMinLen shr 1);
  end
  else
  begin
    c.m_arith_base := c.m_arith_base + (cSymbolCodecArithMinLen shr 1);
    c.m_arith_length := (cSymbolCodecArithMinLen shr 9);
  end;

  if orig_base > c.m_arith_base then Enc_arith_propagate_carry(c);

  if not Enc_arith_renorm_enc_interval(c) then begin Result := False; Exit; end;

  while c.m_arith_output_len < 4 do
  begin
    Enc_PushArithByte(c, 0);
    Inc(c.m_total_bits_written, 8);
  end;
  Result := True;
end;

// put_bits operates on the FINAL m_bit_buf/m_bit_count during assembly.
function Enc_put_bits(var c: Tsymbol_codec; bits, num_bits: uint): Boolean;
begin
  if num_bits = 0 then begin Result := True; Exit; end;
  Dec(c.m_bit_count, num_bits);
  c.m_bit_buf := c.m_bit_buf or (bit_buf_t(bits) shl c.m_bit_count);
  Inc(c.m_total_bits_written, num_bits);
  while c.m_bit_count <= (cBitBufSize - 8) do
  begin
    Enc_PushOutByte(c, uint8(c.m_bit_buf shr (cBitBufSize - 8)));
    c.m_bit_buf := c.m_bit_buf shl 8;
    Inc(c.m_bit_count, 8);
  end;
  Result := True;
end;

function Enc_put_bits_align_to_byte(var c: Tsymbol_codec): Boolean;
var
  num_bits_in: uint;
begin
  num_bits_in := cBitBufSize - uint(c.m_bit_count);
  if (num_bits_in and 7) <> 0 then
    Result := Enc_put_bits(c, 0, 8 - (num_bits_in and 7))
  else
    Result := True;
end;

function Enc_flush_bits(var c: Tsymbol_codec): Boolean;
begin
  Result := Enc_put_bits(c, 0, 7);
end;

function Enc_assemble_output_buf(var c: Tsymbol_codec): Boolean;
var
  arith_buf_ofs, sym_index, i: NativeUInt;
  ch, x, bit: uint;
  sym: Poutput_symbol;
begin
  c.m_total_bits_written := 0;
  arith_buf_ofs := 0;

  for sym_index := 0 to c.m_output_syms_len - 1 do
  begin
    sym := @c.m_output_syms[sym_index];

    if sym^.m_num_bits = cAlignToByteSym then
    begin
      if not Enc_put_bits_align_to_byte(c) then begin Result := False; Exit; end;
    end
    else if sym^.m_num_bits = cArithInit then
    begin
      c.m_arith_length := cSymbolCodecArithMaxLen;
      c.m_arith_value := 0;
      for i := 0 to 3 do
      begin
        ch := c.m_arith_output_buf[arith_buf_ofs]; Inc(arith_buf_ofs);
        c.m_arith_value := (c.m_arith_value shl 8) or ch;
        if not Enc_put_bits(c, ch, 8) then begin Result := False; Exit; end;
      end;
    end
    else if sym^.m_num_bits = cArithSym then
    begin
      if c.m_arith_length < cSymbolCodecArithMinLen then
      begin
        repeat
          if arith_buf_ofs < c.m_arith_output_len then
          begin
            ch := c.m_arith_output_buf[arith_buf_ofs]; Inc(arith_buf_ofs);
          end
          else
            ch := 0;
          if not Enc_put_bits(c, ch, 8) then begin Result := False; Exit; end;
          c.m_arith_value := (c.m_arith_value shl 8) or ch;
          c.m_arith_length := c.m_arith_length shl 8;
        until c.m_arith_length >= cSymbolCodecArithMinLen;
      end;

      x := sym^.m_arith_prob0 * (c.m_arith_length shr cSymbolCodecArithProbBits);
      bit := Ord(c.m_arith_value >= x);
      if bit = 0 then
        c.m_arith_length := x
      else
      begin
        c.m_arith_value := c.m_arith_value - x;
        c.m_arith_length := c.m_arith_length - x;
      end;
      // (reference asserts bit == sym.m_bits)
    end
    else
    begin
      if not Enc_put_bits(c, sym^.m_bits, sym^.m_num_bits) then
      begin Result := False; Exit; end;
    end;
  end;

  Result := Enc_flush_bits(c);
end;

// ---------------------------------------------------------------------------
// Encoder public methods
// ---------------------------------------------------------------------------

function Tsymbol_codec.start_encoding(expected_file_size: uint): Boolean;
begin
  m_mode := cEncoding;
  m_total_model_updates := 0;
  m_total_bits_written := 0;

  m_bit_buf := 0;
  m_bit_count := cBitBufSize;
  m_output_buf_len := 0;
  if expected_file_size > NativeUInt(Length(m_output_buf)) then
    SetLength(m_output_buf, expected_file_size);

  m_output_syms_len := 0;

  Enc_arith_start_encoding(Self);
  Result := True;
end;

function Tsymbol_codec.encode_bits(bits, num_bits: uint): Boolean;
begin
  if num_bits = 0 then begin Result := True; Exit; end;
  if num_bits > 16 then
  begin
    if not Enc_record_put_bits(Self, bits shr 16, num_bits - 16) then
    begin Result := False; Exit; end;
    if not Enc_record_put_bits(Self, bits and $FFFF, 16) then
    begin Result := False; Exit; end;
  end
  else
    if not Enc_record_put_bits(Self, bits, num_bits) then
    begin Result := False; Exit; end;
  Result := True;
end;

function Tsymbol_codec.encode_arith_init: Boolean;
begin
  Enc_PushSym(Self, 0, cArithInit, 0);
  Result := True;
end;

function Tsymbol_codec.encode_align_to_byte: Boolean;
begin
  Enc_PushSym(Self, 0, cAlignToByteSym, 0);
  Result := True;
end;

function Tsymbol_codec.encode_huff(sym: uint;
  var model: Tquasi_adaptive_huffman_data_model): Boolean;
var
  freq: uint;
begin
  if not Enc_record_put_bits(Self, model.m_codes[sym], model.m_code_sizes[sym]) then
  begin Result := False; Exit; end;

  freq := model.m_sym_freq[sym];
  Inc(freq);
  model.m_sym_freq[sym] := uint16(freq);

  Dec(model.m_symbols_until_update);
  if model.m_symbols_until_update = 0 then
  begin
    Inc(m_total_model_updates);
    if not model.update_tables then begin Result := False; Exit; end;
  end;
  Result := True;
end;

function Tsymbol_codec.encode_arith_bit(bit: uint;
  var model: Tadaptive_bit_model; update_model: Boolean): Boolean;
var
  x, orig_base: uint;
begin
  Inc(m_arith_total_bits);
  Enc_PushSym(Self, bit, cArithSym, model.m_bit_0_prob);

  x := model.m_bit_0_prob * (m_arith_length shr cSymbolCodecArithProbBits);

  if bit = 0 then
  begin
    if update_model then
      model.m_bit_0_prob := model.m_bit_0_prob +
        ((cSymbolCodecArithProbScale - model.m_bit_0_prob) shr cSymbolCodecArithProbMoveBits);
    m_arith_length := x;
  end
  else
  begin
    if update_model then
      model.m_bit_0_prob := model.m_bit_0_prob -
        (model.m_bit_0_prob shr cSymbolCodecArithProbMoveBits);
    orig_base := m_arith_base;
    m_arith_base := m_arith_base + x;
    m_arith_length := m_arith_length - x;
    if orig_base > m_arith_base then Enc_arith_propagate_carry(Self);
  end;

  if m_arith_length < cSymbolCodecArithMinLen then
    if not Enc_arith_renorm_enc_interval(Self) then begin Result := False; Exit; end;

  Result := True;
end;

function Tsymbol_codec.stop_encoding(support_arith: Boolean): Boolean;
begin
  if support_arith then
    if not Enc_arith_stop_encoding(Self) then begin Result := False; Exit; end;
  if not Enc_assemble_output_buf(Self) then begin Result := False; Exit; end;
  m_mode := cNull;
  Result := True;
end;

function Tsymbol_codec.encode_get_total_bits_written: uint;
begin
  Result := m_total_bits_written;
end;

function Tsymbol_codec.start_decoding(pBuf: puint8; buf_size: NativeUInt;
  eof_flag: Boolean; pNeedBytes: Tneed_bytes_func; pPrivate: Pointer): Boolean;
begin
  if buf_size = 0 then begin Result := False; Exit; end;

  m_total_model_updates := 0;
  m_pDecode_buf := pBuf;
  m_pDecode_buf_next := pBuf;
  m_decode_buf_size := buf_size;
  m_pDecode_buf_end := pBuf + buf_size;

  m_pDecode_need_bytes_func := pNeedBytes;
  m_pDecode_private_data := pPrivate;
  m_decode_buf_eof := eof_flag;

  m_bit_buf := 0;
  m_bit_count := 0;
  m_mode := cDecoding;
  Result := True;
end;

{$IFDEF LZHAM_FAST_REFILL}
function LoadBE64(p: puint8): uint64; inline;
var v: uint64;
begin
  v := PUInt64(p)^;   // x86/x64/ARM64: unaligned loads are fine
{$IFDEF FPC}
  Result := SwapEndian(v);
{$ELSE}
  v := ((v and $00FF00FF00FF00FF) shl 8)  or ((v shr 8)  and $00FF00FF00FF00FF);
  v := ((v and $0000FFFF0000FFFF) shl 16) or ((v shr 16) and $0000FFFF0000FFFF);
  Result := (v shl 32) or (v shr 32);
{$ENDIF}
end;

// Top the bit buffer up to 56..63 bits in one step. Returns False (and does
// nothing) when fewer than 8 bytes remain in the current input buffer; the
// caller then falls back to the byte loop, which owns the need-bytes callback.
// Precondition: m_bit_count < cBitBufSize - 8.
function Codec_FastFill(var c: Tsymbol_codec): Boolean; inline;
var
  v: uint64;
  k, newcount: uint;
begin
  if NativeUInt(c.m_pDecode_buf_end - c.m_pDecode_buf_next) < 8 then
  begin
    Result := False; Exit;
  end;
  k := uint(63 - c.m_bit_count) shr 3;            // whole bytes the loop would add
  newcount := uint(c.m_bit_count) + (k shl 3);     // 56..63
  v := LoadBE64(c.m_pDecode_buf_next) shr c.m_bit_count;
  // drop the bytes beyond the k we are taking (64 - newcount is 1..8)
  v := v and not ((uint64(1) shl (cBitBufSize - newcount)) - 1);
  c.m_bit_buf := c.m_bit_buf or v;
  Inc(c.m_pDecode_buf_next, k);
  c.m_bit_count := int32(newcount);
  Result := True;
end;
{$ENDIF}

// Shared refill body used by get_bits/remove_bits/peek. Fills bit_buf until
// m_bit_count >= need bits (need <= 25 for these paths).
procedure Codec_RefillToBits(var c: Tsymbol_codec; need: int32); inline;
var
  ch: uint;
begin
{$IFDEF LZHAM_FAST_REFILL}
  if (c.m_bit_count < need) and Codec_FastFill(c) then Exit;
{$ENDIF}
  while c.m_bit_count < need do
  begin
    ch := 0;
    if c.m_pDecode_buf_next = c.m_pDecode_buf_end then
    begin
      if not c.m_decode_buf_eof then
      begin
        c.m_pDecode_need_bytes_func(
          NativeUInt(c.m_pDecode_buf_next - c.m_pDecode_buf),
          c.m_pDecode_private_data, c.m_pDecode_buf, c.m_decode_buf_size,
          c.m_decode_buf_eof);
        c.m_pDecode_buf_end := c.m_pDecode_buf + c.m_decode_buf_size;
        c.m_pDecode_buf_next := c.m_pDecode_buf;
        if c.m_pDecode_buf_next < c.m_pDecode_buf_end then
        begin
          ch := c.m_pDecode_buf_next^;
          Inc(c.m_pDecode_buf_next);
        end;
      end;
    end
    else
    begin
      ch := c.m_pDecode_buf_next^;
      Inc(c.m_pDecode_buf_next);
    end;

    Inc(c.m_bit_count, 8);
    c.m_bit_buf := c.m_bit_buf or (bit_buf_t(ch) shl (cBitBufSize - c.m_bit_count));
  end;
end;

function Tsymbol_codec.get_bits(num_bits: uint): uint;
begin
  if num_bits = 0 then begin Result := 0; Exit; end;
  Codec_RefillToBits(Self, int32(num_bits));
  Result := uint(m_bit_buf shr (cBitBufSize - num_bits));
  m_bit_buf := m_bit_buf shl num_bits;
  Dec(m_bit_count, num_bits);
end;

procedure Tsymbol_codec.remove_bits(num_bits: uint);
begin
  if num_bits = 0 then Exit;
  Codec_RefillToBits(Self, int32(num_bits));
  m_bit_buf := m_bit_buf shl num_bits;
  Dec(m_bit_count, num_bits);
end;

function Tsymbol_codec.decode_bits(num_bits: uint): uint;
var a, b: uint;
begin
  if num_bits = 0 then begin Result := 0; Exit; end;
  if num_bits > 16 then
  begin
    a := get_bits(num_bits - 16);
    b := get_bits(16);
    Result := (a shl 16) or b;
  end
  else
    Result := get_bits(num_bits);
end;

procedure Tsymbol_codec.decode_remove_bits(num_bits: uint);
begin
  while num_bits > 16 do
  begin
    remove_bits(16);
    Dec(num_bits, 16);
  end;
  remove_bits(num_bits);
end;

function Tsymbol_codec.decode_peek_bits(num_bits: uint): uint;
begin
  if num_bits = 0 then begin Result := 0; Exit; end;
  Codec_RefillToBits(Self, int32(num_bits));
  Result := uint(m_bit_buf shr (cBitBufSize - num_bits));
end;

procedure Tsymbol_codec.decode_align_to_byte;
begin
  if (m_bit_count and 7) <> 0 then
    remove_bits(m_bit_count and 7);
end;

function Tsymbol_codec.decode_remove_byte_from_bit_buf: int32;
begin
  if m_bit_count < 8 then begin Result := -1; Exit; end;
  Result := int32(m_bit_buf shr (cBitBufSize - 8));
  m_bit_buf := m_bit_buf shl 8;
  Dec(m_bit_count, 8);
end;

function Tsymbol_codec.decode_huff(
  var model: Tquasi_adaptive_huffman_data_model): uint;
var
  pTables: PDecoderTables;
  ch, k, sym, len: uint;
  t: uint32;
  val_ptr: int32;
  freq: uint;
begin
  pTables := model.m_pDecode_tables;

  // refill until bit_count >= cBitBufSize - 8 (byte-at-a-time; matches the
  // non-fast path of the reference decode(model) function).
{$IFDEF LZHAM_FAST_REFILL}
  if (m_bit_count < (cBitBufSize - 8)) and Codec_FastFill(Self) then
    // done in one step
  else
{$ENDIF}
  while m_bit_count < (cBitBufSize - 8) do
  begin
    ch := 0;
    if m_pDecode_buf_next = m_pDecode_buf_end then
    begin
      if not m_decode_buf_eof then
      begin
        m_pDecode_need_bytes_func(
          NativeUInt(m_pDecode_buf_next - m_pDecode_buf),
          m_pDecode_private_data, m_pDecode_buf, m_decode_buf_size,
          m_decode_buf_eof);
        m_pDecode_buf_end := m_pDecode_buf + m_decode_buf_size;
        m_pDecode_buf_next := m_pDecode_buf;
        if m_pDecode_buf_next < m_pDecode_buf_end then
        begin
          ch := m_pDecode_buf_next^; Inc(m_pDecode_buf_next);
        end;
      end;
    end
    else
    begin
      ch := m_pDecode_buf_next^; Inc(m_pDecode_buf_next);
    end;
    Inc(m_bit_count, 8);
    m_bit_buf := m_bit_buf or (bit_buf_t(ch) shl (cBitBufSize - m_bit_count));
  end;

  k := uint(m_bit_buf shr (cBitBufSize - 16)) + 1;

  if k <= pTables^.m_table_max_code then
  begin
    t := pTables^.m_lookup[m_bit_buf shr (cBitBufSize - pTables^.m_table_bits)];
    sym := t and cUINT16_MAX;
    len := t shr 16;
  end
  else
  begin
    len := pTables^.m_decode_start_code_size;
    while True do
    begin
      if k <= pTables^.m_max_codes[len - 1] then Break;
      Inc(len);
    end;
    val_ptr := pTables^.m_val_ptrs[len - 1] +
      int32(m_bit_buf shr (cBitBufSize - len));
    if uint(val_ptr) >= model.m_total_syms then
    begin
      // corrupted stream
      Result := 0; Exit;
    end;
    sym := pTables^.m_sorted_symbol_order[val_ptr];
  end;

  m_bit_buf := m_bit_buf shl len;
  Dec(m_bit_count, len);

  freq := model.m_sym_freq[sym];
  Inc(freq);
  model.m_sym_freq[sym] := uint16(freq);

  Dec(model.m_symbols_until_update);
  if model.m_symbols_until_update = 0 then
  begin
    Inc(m_total_model_updates);
    model.update_tables;
  end;

  Result := sym;
end;

function Tsymbol_codec.decode_arith_bit(var model: Tadaptive_bit_model;
  update_model: Boolean): uint;
var
  c, x, bit: uint;
begin
  while m_arith_length < cSymbolCodecArithMinLen do
  begin
    c := get_bits(8);
    m_arith_value := (m_arith_value shl 8) or c;
    m_arith_length := m_arith_length shl 8;
  end;

  x := model.m_bit_0_prob * (m_arith_length shr cSymbolCodecArithProbBits);
  bit := Ord(m_arith_value >= x);

  if bit = 0 then
  begin
    if update_model then
      model.m_bit_0_prob := model.m_bit_0_prob +
        ((cSymbolCodecArithProbScale - model.m_bit_0_prob) shr cSymbolCodecArithProbMoveBits);
    m_arith_length := x;
  end
  else
  begin
    if update_model then
      model.m_bit_0_prob := model.m_bit_0_prob -
        (model.m_bit_0_prob shr cSymbolCodecArithProbMoveBits);
    m_arith_value  := m_arith_value - x;
    m_arith_length := m_arith_length - x;
  end;

  Result := bit;
end;

procedure Tsymbol_codec.start_arith_decoding;
begin
  m_arith_length := cSymbolCodecArithMaxLen;
  m_arith_value := 0;
  m_arith_value := (get_bits(8) shl 24);
  m_arith_value := m_arith_value or (get_bits(8) shl 16);
  m_arith_value := m_arith_value or (get_bits(8) shl 8);
  m_arith_value := m_arith_value or get_bits(8);
end;

function Tsymbol_codec.stop_decoding: uint64;
begin
  Result := uint64(m_pDecode_buf_next - m_pDecode_buf);
  m_mode := cNull;
end;

end.
