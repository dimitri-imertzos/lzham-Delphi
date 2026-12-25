unit LZHAM_State;
{
  LZHAM_State.pas

  Ported from lzham_lzcomp_state.cpp (the lzcompressor::state class + lzdecision
  helpers). This is the LZ coding state: all adaptive models, the bit-cost
  pricing used by the optimal parser, and the two mutating paths advance()
  (updates models during parse) and encode() (emits symbols during output).

  LZHAM_IS_MATCH_MODEL_INDEX(s) == s  (from lzham_lzdecompbase.h).

  Byte-exact fidelity. Overflow/range checks OFF.

  Target: FPC 3.2.2.
}

{$IFDEF FPC}
  {$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}
{$ENDIF}
{$Q-}
{$R-}
{$POINTERMATH ON}

interface

uses
  LZHAM_Types, LZHAM_LZBase, LZHAM_SymbolCodec, LZHAM_MatchAccel;


  const
  cLitComplexity = 1;
  cRep0Complexity = 2;
  cRep3Complexity = 5;
  cLongMatchComplexity = 6;
  cLongMatchComplexityLenThresh = 9;
  cShortMatchComplexity = 7;

type
  pbit_cost_t = ^bit_cost_t;

  // lzdecision: len=0 literal; len>=1 match. dist<0 rep (index=-dist-1),
  // dist>=1 full match.
  Tlzdecision = record
    m_pos:  int32;
    m_len:  int32;
    m_dist: int32;
  end;

  Tlzpriced_decision = record
    m_pos:  int32;
    m_len:  int32;
    m_dist: int32;
    m_cost: bit_cost_t;
  end;

  Tstate = record
    m_cur_ofs:   uint;
    m_cur_state: uint;
    m_match_hist: array[0..cMatchHistSize-1] of int32;

    m_block_start_dict_ofs: uint;

    m_is_match_model:            array[0..cNumStates-1] of Tadaptive_bit_model;
    m_is_rep_model:              array[0..cNumStates-1] of Tadaptive_bit_model;
    m_is_rep0_model:             array[0..cNumStates-1] of Tadaptive_bit_model;
    m_is_rep0_single_byte_model: array[0..cNumStates-1] of Tadaptive_bit_model;
    m_is_rep1_model:             array[0..cNumStates-1] of Tadaptive_bit_model;
    m_is_rep2_model:             array[0..cNumStates-1] of Tadaptive_bit_model;

    m_lit_table:       Tquasi_adaptive_huffman_data_model;
    m_delta_lit_table: Tquasi_adaptive_huffman_data_model;
    m_main_table:      Tquasi_adaptive_huffman_data_model;
    m_rep_len_table:   array[0..1] of Tquasi_adaptive_huffman_data_model;
    m_large_len_table: array[0..1] of Tquasi_adaptive_huffman_data_model;
    m_dist_lsb_table:  Tquasi_adaptive_huffman_data_model;

    procedure clear_state;
    function init(var lzbase: TCLZBase; table_max_update_interval,
      table_update_interval_slow_rate: uint): Boolean;
    procedure reset;

    function get_cost(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
      const lzdec: Tlzdecision): bit_cost_t;
    function get_len2_match_cost(var lzbase: TCLZBase; dict_pos, len2_match_dist,
      is_match_model_index: uint): bit_cost_t;
    function get_lit_cost(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
      dict_pos, lit_pred0, is_match_model_index: uint): bit_cost_t;
    procedure get_rep_match_costs(dict_pos: uint; pBitcosts: pbit_cost_t;
      match_hist_index: uint; min_len, max_len: int32; is_match_model_index: uint);
    procedure get_full_match_costs(var lzbase: TCLZBase; dict_pos: uint;
      pBitcosts: pbit_cost_t; match_dist: uint; min_len, max_len: int32;
      is_match_model_index: uint);

    function advance(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
      const lzdec: Tlzdecision): Boolean;
    function encode(var codec: Tsymbol_codec; var lzbase: TCLZBase;
      const dict: Tsearch_accelerator; const lzdec: Tlzdecision): Boolean;

    function encode_eob(var codec: Tsymbol_codec; const dict: Tsearch_accelerator;
      dict_pos: uint): Boolean;
    function encode_reset_state_partial(var codec: Tsymbol_codec;
      const dict: Tsearch_accelerator; dict_pos: uint): Boolean;

    procedure update_match_hist(match_dist: uint);
    function find_match_dist(match_dist: uint): int32;
    procedure reset_state_partial;
    procedure start_of_block(const dict: Tsearch_accelerator; cur_ofs, block_index: uint);
    procedure reset_update_rate;
    procedure reset_tables;
    procedure AssignFrom(const src: Tstate);
    procedure FreeModels;

    function get_pred_char(const dict: Tsearch_accelerator; pos, backward_ofs: int32): uint;
  end;
  Pstate = ^Tstate;

// lzdecision helpers
function lzdec_is_lit(const d: Tlzdecision): Boolean; inline;
function lzdec_is_match(const d: Tlzdecision): Boolean; inline;
function lzdec_is_rep(const d: Tlzdecision): Boolean; inline;
function lzdec_get_len(const d: Tlzdecision): uint; inline;
function lzdec_get_match_dist(const d: Tlzdecision; const s: Tstate): uint;
function lzdec_get_complexity(const d: Tlzdecision): uint;
function lzdec_get_min_codable_len(const d: Tlzdecision): uint;

procedure state_base_partial_advance(var m_cur_state: uint;
  var m_match_hist: array of int32; var m_cur_ofs: uint; const lzdec: Tlzdecision);

function get_huge_match_code_len(len: uint): uint;
function get_huge_match_code_bits(len: uint): uint;

implementation



function get_huge_match_code_len(len: uint): uint;
begin
  Dec(len, cMaxMatchLen + 1);
  if len < 256 then Result := 1 + 8
  else if len < (256 + 1024) then Result := 2 + 10
  else if len < (256 + 1024 + 4096) then Result := 3 + 12
  else Result := 3 + 16;
end;

function get_huge_match_code_bits(len: uint): uint;
var r: uint;
begin
  Dec(len, cMaxMatchLen + 1);
  if len < 256 then Result := len
  else if len < (256 + 1024) then
  begin
    r := len - 256;
    Result := r or (2 shl 10);
  end
  else if len < (256 + 1024 + 4096) then
  begin
    r := len - (256 + 1024);
    Result := r or (6 shl 12);
  end
  else
  begin
    r := len - (256 + 1024 + 4096);
    Result := r or (7 shl 16);
  end;
end;

// -- lzdecision helpers -----------------------------------------------------

function lzdec_is_lit(const d: Tlzdecision): Boolean;
begin Result := d.m_len = 0; end;

function lzdec_is_match(const d: Tlzdecision): Boolean;
begin Result := d.m_len > 0; end;

function lzdec_is_rep(const d: Tlzdecision): Boolean;
begin Result := d.m_dist < 0; end;

function lzdec_get_len(const d: Tlzdecision): uint;
begin if d.m_len > 1 then Result := d.m_len else Result := 1; end;

function lzdec_get_match_dist(const d: Tlzdecision; const s: Tstate): uint;
var index: int32;
begin
  if not lzdec_is_match(d) then Result := 0
  else if lzdec_is_rep(d) then
  begin
    index := -d.m_dist - 1;
    Result := uint(s.m_match_hist[index]);
  end
  else
    Result := uint(d.m_dist);
end;

function lzdec_get_complexity(const d: Tlzdecision): uint;
begin
  if lzdec_is_lit(d) then Result := cLitComplexity
  else if lzdec_is_rep(d) then Result := 1 + uint(-d.m_dist)
  else if lzdec_get_len(d) >= cLongMatchComplexityLenThresh then Result := cLongMatchComplexity
  else Result := cShortMatchComplexity;
end;

function lzdec_get_min_codable_len(const d: Tlzdecision): uint;
begin
  if lzdec_is_lit(d) or (d.m_dist = -1) then Result := 1
  else Result := cMinMatchLen;
end;

procedure state_base_partial_advance(var m_cur_state: uint;
  var m_match_hist: array of int32; var m_cur_ofs: uint; const lzdec: Tlzdecision);
var
  match_hist_index, dist: int32;
  tmp: int32;
begin
  if lzdec.m_len = 0 then
  begin
    if m_cur_state < 4 then m_cur_state := 0
    else if m_cur_state < 10 then Dec(m_cur_state, 3)
    else Dec(m_cur_state, 6);
  end
  else
  begin
    if lzdec.m_dist < 0 then
    begin
      match_hist_index := -lzdec.m_dist - 1;
      if match_hist_index = 0 then
      begin
        if lzdec.m_len = 1 then
        begin
          if m_cur_state < cNumLitStates then m_cur_state := 9 else m_cur_state := 11;
        end
        else
        begin
          if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
        end;
      end
      else
      begin
        if match_hist_index = 1 then
        begin
          tmp := m_match_hist[0]; m_match_hist[0] := m_match_hist[1]; m_match_hist[1] := tmp;
        end
        else if match_hist_index = 2 then
        begin
          dist := m_match_hist[2];
          m_match_hist[2] := m_match_hist[1];
          m_match_hist[1] := m_match_hist[0];
          m_match_hist[0] := dist;
        end
        else
        begin
          dist := m_match_hist[3];
          m_match_hist[3] := m_match_hist[2];
          m_match_hist[2] := m_match_hist[1];
          m_match_hist[1] := m_match_hist[0];
          m_match_hist[0] := dist;
        end;
        if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
      end;
    end
    else
    begin
      m_match_hist[3] := m_match_hist[2];
      m_match_hist[2] := m_match_hist[1];
      m_match_hist[1] := m_match_hist[0];
      m_match_hist[0] := lzdec.m_dist;
      if m_cur_state < cNumLitStates then m_cur_state := cNumLitStates
      else m_cur_state := cNumLitStates + 3;
    end;
  end;
  m_cur_ofs := uint(lzdec.m_pos) + lzdec_get_len(lzdec);
end;

// -- state lifecycle --------------------------------------------------------

procedure Tstate.clear_state;
begin
  m_cur_ofs := 0;
  m_cur_state := 0;
  m_block_start_dict_ofs := 0;
  m_rep_len_table[0].clear; m_rep_len_table[1].clear;
  m_large_len_table[0].clear; m_large_len_table[1].clear;
  m_main_table.clear;
  m_dist_lsb_table.clear;
  m_lit_table.clear;
  m_delta_lit_table.clear;
  m_match_hist[0] := 1; m_match_hist[1] := 1; m_match_hist[2] := 1; m_match_hist[3] := 1;
end;

function AssignHuff(var dst: Tquasi_adaptive_huffman_data_model;
  const src: Tquasi_adaptive_huffman_data_model): Boolean;
begin
  Result := dst.init2(True, src.m_total_syms, src.m_max_update_interval,
    src.m_adapt_rate, nil);
end;

function Tstate.init(var lzbase: TCLZBase; table_max_update_interval,
  table_update_interval_slow_rate: uint): Boolean;
var
  i: Integer;
begin
  m_cur_ofs := 0;
  m_cur_state := 0;
  m_block_start_dict_ofs := 0;

  // FIX: the C++ adaptive_bit_model has a constructor that calls clear()
  // (m_bit_0_prob := 1 shl (cSymbolCodecArithProbBits-1) = 1024). As plain
  // Pascal records these start at 0 (TLZCompressor is FillChar'd / New'd),
  // and m_bit_0_prob = 0 makes encode_arith_bit compute
  //     x := 0 * (m_arith_length shr 11) = 0
  // then, for bit = 0, m_arith_length := x = 0. The very next
  // Enc_arith_renorm_enc_interval spins forever, because 0 shl 8 = 0, pushing
  // one byte per iteration into m_arith_output_buf - which grows by DOUBLING.
  // That is the runaway allocation (tens of GB within seconds).
  // Tstate.reset does this correctly; init never did.
  for i := 0 to cNumStates - 1 do
  begin
    m_is_match_model[i].clear;
    m_is_rep_model[i].clear;
    m_is_rep0_model[i].clear;
    m_is_rep0_single_byte_model[i].clear;
    m_is_rep1_model[i].clear;
    m_is_rep2_model[i].clear;
  end;

  Result :=
    m_rep_len_table[0].init2(True, cNumHugeMatchCodes + (cMaxMatchLen - cMinMatchLen + 1),
      table_max_update_interval, table_update_interval_slow_rate, nil) and
    AssignHuff(m_rep_len_table[1], m_rep_len_table[0]) and
    m_large_len_table[0].init2(True, cNumHugeMatchCodes + cLZXNumSecondaryLengths,
      table_max_update_interval, table_update_interval_slow_rate, nil) and
    AssignHuff(m_large_len_table[1], m_large_len_table[0]) and
    m_main_table.init2(True,
      cLZXNumSpecialLengths + (lzbase.base.m_num_lzx_slots - cLZXLowestUsableMatchSlot) * 8,
      table_max_update_interval, table_update_interval_slow_rate, nil) and
    m_dist_lsb_table.init2(True, 16,
      table_max_update_interval, table_update_interval_slow_rate, nil) and
    m_lit_table.init2(True, 256,
      table_max_update_interval, table_update_interval_slow_rate, nil) and
    m_delta_lit_table.init2(True, 256,
      table_max_update_interval, table_update_interval_slow_rate, nil);

  m_match_hist[0] := 1; m_match_hist[1] := 1; m_match_hist[2] := 1; m_match_hist[3] := 1;
end;

procedure Tstate.reset;
var i: Integer;
begin
  m_cur_ofs := 0;
  m_cur_state := 0;
  m_block_start_dict_ofs := 0;
  for i := 0 to cNumStates - 1 do
  begin
    m_is_match_model[i].clear;
    m_is_rep_model[i].clear;
    m_is_rep0_model[i].clear;
    m_is_rep0_single_byte_model[i].clear;
    m_is_rep1_model[i].clear;
    m_is_rep2_model[i].clear;
  end;
  m_rep_len_table[0].reset; m_rep_len_table[1].reset;
  m_large_len_table[0].reset; m_large_len_table[1].reset;
  m_main_table.reset;
  m_dist_lsb_table.reset;
  m_lit_table.reset;
  m_delta_lit_table.reset;
  m_match_hist[0] := 1; m_match_hist[1] := 1; m_match_hist[2] := 1; m_match_hist[3] := 1;
end;

function Tstate.get_pred_char(const dict: Tsearch_accelerator; pos, backward_ofs: int32): uint;
var limit: int32;
begin
  limit := pos - int32(m_block_start_dict_ofs);
  if backward_ofs > limit then Result := 0
  else Result := dict.m_dict[(pos - backward_ofs) and int32(dict.m_max_dict_size_mask)];
end;

// -- cost model -------------------------------------------------------------

function Tstate.get_cost(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
  const lzdec: Tlzdecision): bit_cost_t;
var
  is_match_model_index, lit, rep_lit0, delta_lit: uint;
  cost: bit_cost_t;
  match_hist_index: int32;
  match_slot, match_extra, match_low_sym, match_high_sym, main_sym, num_extra_bits: uint;
  s_ge_lit: uint;   // 0/1 for m_cur_state >= cNumLitStates
begin
  if m_cur_state >= cNumLitStates then s_ge_lit := 1 else s_ge_lit := 0;

  is_match_model_index := m_cur_state;
  cost := m_is_match_model[is_match_model_index].get_cost(Ord(lzdec_is_match(lzdec)));

  if not lzdec_is_match(lzdec) then
  begin
    lit := dict.m_dict[lzdec.m_pos];
    if m_cur_state < cNumLitStates then
      cost := cost + m_lit_table.get_cost(lit)
    else
    begin
      rep_lit0 := dict.m_dict[(lzdec.m_pos - m_match_hist[0]) and int32(dict.m_max_dict_size_mask)];
      delta_lit := rep_lit0 xor lit;
      cost := cost + m_delta_lit_table.get_cost(delta_lit);
    end;
  end
  else
  begin
    if lzdec.m_dist < 0 then
    begin
      cost := cost + m_is_rep_model[m_cur_state].get_cost(1);
      match_hist_index := -lzdec.m_dist - 1;

      if match_hist_index = 0 then
      begin
        cost := cost + m_is_rep0_model[m_cur_state].get_cost(1);
        if lzdec.m_len = 1 then
          cost := cost + m_is_rep0_single_byte_model[m_cur_state].get_cost(1)
        else
        begin
          cost := cost + m_is_rep0_single_byte_model[m_cur_state].get_cost(0);
          if uint(lzdec.m_len) > cMaxMatchLen then
            cost := cost + get_huge_match_code_len(lzdec.m_len) +
              m_rep_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - cMinMatchLen)
          else
            cost := cost + m_rep_len_table[s_ge_lit].get_cost(lzdec.m_len - cMinMatchLen);
        end;
      end
      else
      begin
        if uint(lzdec.m_len) > cMaxMatchLen then
          cost := cost + get_huge_match_code_len(lzdec.m_len) +
            m_rep_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - cMinMatchLen)
        else
          cost := cost + m_rep_len_table[s_ge_lit].get_cost(lzdec.m_len - cMinMatchLen);

        cost := cost + m_is_rep0_model[m_cur_state].get_cost(0);
        if match_hist_index = 1 then
          cost := cost + m_is_rep1_model[m_cur_state].get_cost(1)
        else
        begin
          cost := cost + m_is_rep1_model[m_cur_state].get_cost(0);
          if match_hist_index = 2 then
            cost := cost + m_is_rep2_model[m_cur_state].get_cost(1)
          else
            cost := cost + m_is_rep2_model[m_cur_state].get_cost(0);
        end;
      end;
    end
    else
    begin
      cost := cost + m_is_rep_model[m_cur_state].get_cost(0);
      lzbase.compute_lzx_position_slot(lzdec.m_dist, match_slot, match_extra);

      if lzdec.m_len >= 9 then
      begin
        match_low_sym := 7;
        if uint(lzdec.m_len) > cMaxMatchLen then
          cost := cost + get_huge_match_code_len(lzdec.m_len) +
            m_large_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - 9)
        else
          cost := cost + m_large_len_table[s_ge_lit].get_cost(lzdec.m_len - 9);
      end
      else
        match_low_sym := lzdec.m_len - 2;

      match_high_sym := match_slot - cLZXLowestUsableMatchSlot;
      main_sym := match_low_sym or (match_high_sym shl 3);
      cost := cost + m_main_table.get_cost(cLZXNumSpecialLengths + main_sym);

      num_extra_bits := g_lzx_position_extra_bits[match_slot];
      if num_extra_bits < 3 then
        cost := cost + convert_to_scaled_bitcost(num_extra_bits)
      else
      begin
        if num_extra_bits > 4 then
          cost := cost + convert_to_scaled_bitcost(num_extra_bits - 4);
        cost := cost + m_dist_lsb_table.get_cost(match_extra and 15);
      end;
    end;
  end;

  Result := cost;
end;

function Tstate.get_len2_match_cost(var lzbase: TCLZBase; dict_pos, len2_match_dist,
  is_match_model_index: uint): bit_cost_t;
var
  cost: bit_cost_t;
  match_slot, match_extra, match_low_sym, match_high_sym, main_sym, num_extra_bits: uint;
begin
  cost := m_is_match_model[is_match_model_index].get_cost(1);
  cost := cost + m_is_rep_model[m_cur_state].get_cost(0);

  lzbase.compute_lzx_position_slot(len2_match_dist, match_slot, match_extra);
  match_low_sym := 0;  // match_len(2)-2
  match_high_sym := match_slot - cLZXLowestUsableMatchSlot;
  main_sym := match_low_sym or (match_high_sym shl 3);
  cost := cost + m_main_table.get_cost(cLZXNumSpecialLengths + main_sym);

  num_extra_bits := g_lzx_position_extra_bits[match_slot];
  if num_extra_bits < 3 then
    cost := cost + convert_to_scaled_bitcost(num_extra_bits)
  else
  begin
    if num_extra_bits > 4 then
      cost := cost + convert_to_scaled_bitcost(num_extra_bits - 4);
    cost := cost + m_dist_lsb_table.get_cost(match_extra and 15);
  end;
  Result := cost;
end;

function Tstate.get_lit_cost(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
  dict_pos, lit_pred0, is_match_model_index: uint): bit_cost_t;
var
  cost: bit_cost_t;
  lit, rep_lit0, delta_lit: uint;
begin
  cost := m_is_match_model[is_match_model_index].get_cost(0);
  lit := dict.m_dict[dict_pos];
  if m_cur_state < cNumLitStates then
    cost := cost + m_lit_table.get_cost(lit)
  else
  begin
    rep_lit0 := dict.m_dict[(dict_pos - uint(m_match_hist[0])) and dict.m_max_dict_size_mask];
    delta_lit := rep_lit0 xor lit;
    cost := cost + m_delta_lit_table.get_cost(delta_lit);
  end;
  Result := cost;
end;

procedure Tstate.get_rep_match_costs(dict_pos: uint; pBitcosts: pbit_cost_t;
  match_hist_index: uint; min_len, max_len: int32; is_match_model_index: uint);
var
  s_ge_lit: uint;
  base_cost, rep0_match_base_cost: bit_cost_t;
  match_len: int32;
begin
  if m_cur_state >= cNumLitStates then s_ge_lit := 1 else s_ge_lit := 0;

  base_cost := m_is_match_model[is_match_model_index].get_cost(1);
  base_cost := base_cost + m_is_rep_model[m_cur_state].get_cost(1);

  if match_hist_index = 0 then
    base_cost := base_cost + m_is_rep0_model[m_cur_state].get_cost(1)
  else
  begin
    base_cost := base_cost + m_is_rep0_model[m_cur_state].get_cost(0);
    if match_hist_index = 1 then
      base_cost := base_cost + m_is_rep1_model[m_cur_state].get_cost(1)
    else
    begin
      base_cost := base_cost + m_is_rep1_model[m_cur_state].get_cost(0);
      if match_hist_index = 2 then
        base_cost := base_cost + m_is_rep2_model[m_cur_state].get_cost(1)
      else
        base_cost := base_cost + m_is_rep2_model[m_cur_state].get_cost(0);
    end;
  end;

  if match_hist_index = 0 then
  begin
    if min_len = 1 then
    begin
      pBitcosts[1] := base_cost + m_is_rep0_single_byte_model[m_cur_state].get_cost(1);
      Inc(min_len);
    end;
    rep0_match_base_cost := base_cost + m_is_rep0_single_byte_model[m_cur_state].get_cost(0);
    for match_len := min_len to max_len do
    begin
      if uint(match_len) > cMaxMatchLen then
        pBitcosts[match_len] := get_huge_match_code_len(match_len) + rep0_match_base_cost +
          m_rep_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - cMinMatchLen)
      else
        pBitcosts[match_len] := rep0_match_base_cost +
          m_rep_len_table[s_ge_lit].get_cost(match_len - cMinMatchLen);
    end;
  end
  else
  begin
    for match_len := min_len to max_len do
    begin
      if uint(match_len) > cMaxMatchLen then
        pBitcosts[match_len] := get_huge_match_code_len(match_len) + base_cost +
          m_rep_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - cMinMatchLen)
      else
        pBitcosts[match_len] := base_cost +
          m_rep_len_table[s_ge_lit].get_cost(match_len - cMinMatchLen);
    end;
  end;
end;

procedure Tstate.get_full_match_costs(var lzbase: TCLZBase; dict_pos: uint;
  pBitcosts: pbit_cost_t; match_dist: uint; min_len, max_len: int32;
  is_match_model_index: uint);
var
  s_ge_lit: uint;
  cost, len_cost: bit_cost_t;
  match_slot, match_extra, num_extra_bits, match_high_sym, match_low_sym, main_sym: uint;
  match_len: int32;
begin
  if m_cur_state >= cNumLitStates then s_ge_lit := 1 else s_ge_lit := 0;

  cost := m_is_match_model[is_match_model_index].get_cost(1);
  cost := cost + m_is_rep_model[m_cur_state].get_cost(0);

  lzbase.compute_lzx_position_slot(match_dist, match_slot, match_extra);
  num_extra_bits := g_lzx_position_extra_bits[match_slot];

  if num_extra_bits < 3 then
    cost := cost + convert_to_scaled_bitcost(num_extra_bits)
  else
  begin
    if num_extra_bits > 4 then
      cost := cost + convert_to_scaled_bitcost(num_extra_bits - 4);
    cost := cost + m_dist_lsb_table.get_cost(match_extra and 15);
  end;

  match_high_sym := match_slot - cLZXLowestUsableMatchSlot;

  for match_len := min_len to max_len do
  begin
    len_cost := cost;
    if match_len >= 9 then
    begin
      match_low_sym := 7;
      if uint(match_len) > cMaxMatchLen then
        len_cost := len_cost + get_huge_match_code_len(match_len) +
          m_large_len_table[s_ge_lit].get_cost((cMaxMatchLen + 1) - 9)
      else
        len_cost := len_cost + m_large_len_table[s_ge_lit].get_cost(match_len - 9);
    end
    else
      match_low_sym := match_len - 2;

    main_sym := match_low_sym or (match_high_sym shl 3);
    pBitcosts[match_len] := len_cost + m_main_table.get_cost(cLZXNumSpecialLengths + main_sym);
  end;
end;

// -- advance (parse-time model update) --------------------------------------

function Tstate.advance(var lzbase: TCLZBase; const dict: Tsearch_accelerator;
  const lzdec: Tlzdecision): Boolean;
var
  is_match_model_index, lit, rep_lit0, delta_lit: uint;
  match_hist_index: int32;
  match_slot, match_extra, match_low_sym, match_high_sym, main_sym, num_extra_bits: uint;
  large_len_sym: int32;
  s_ge_lit: uint;
  dist, tmp: int32;
begin
  if m_cur_state >= cNumLitStates then s_ge_lit := 1 else s_ge_lit := 0;

  is_match_model_index := m_cur_state;
  m_is_match_model[is_match_model_index].update(Ord(lzdec_is_match(lzdec)));

  if not lzdec_is_match(lzdec) then
  begin
    lit := dict.m_dict[lzdec.m_pos];
    if m_cur_state < cNumLitStates then
    begin
      if not m_lit_table.update_sym(lit) then begin Result := False; Exit; end;
    end
    else
    begin
      rep_lit0 := dict.m_dict[(lzdec.m_pos - m_match_hist[0]) and int32(dict.m_max_dict_size_mask)];
      delta_lit := rep_lit0 xor lit;
      if not m_delta_lit_table.update_sym(delta_lit) then begin Result := False; Exit; end;
    end;
    if m_cur_state < 4 then m_cur_state := 0
    else if m_cur_state < 10 then Dec(m_cur_state, 3)
    else Dec(m_cur_state, 6);
  end
  else
  begin
    if lzdec.m_dist < 0 then
    begin
      m_is_rep_model[m_cur_state].update(1);
      match_hist_index := -lzdec.m_dist - 1;

      if match_hist_index = 0 then
      begin
        m_is_rep0_model[m_cur_state].update(1);
        if lzdec.m_len = 1 then
        begin
          m_is_rep0_single_byte_model[m_cur_state].update(1);
          if m_cur_state < cNumLitStates then m_cur_state := 9 else m_cur_state := 11;
        end
        else
        begin
          m_is_rep0_single_byte_model[m_cur_state].update(0);
          if uint(lzdec.m_len) > cMaxMatchLen then
          begin
            if not m_rep_len_table[s_ge_lit].update_sym((cMaxMatchLen + 1) - cMinMatchLen) then begin Result := False; Exit; end;
          end
          else
            if not m_rep_len_table[s_ge_lit].update_sym(lzdec.m_len - cMinMatchLen) then begin Result := False; Exit; end;
          if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
        end;
      end
      else
      begin
        m_is_rep0_model[m_cur_state].update(0);
        if uint(lzdec.m_len) > cMaxMatchLen then
        begin
          if not m_rep_len_table[s_ge_lit].update_sym((cMaxMatchLen + 1) - cMinMatchLen) then begin Result := False; Exit; end;
        end
        else
          if not m_rep_len_table[s_ge_lit].update_sym(lzdec.m_len - cMinMatchLen) then begin Result := False; Exit; end;

        if match_hist_index = 1 then
        begin
          m_is_rep1_model[m_cur_state].update(1);
          tmp := m_match_hist[0]; m_match_hist[0] := m_match_hist[1]; m_match_hist[1] := tmp;
        end
        else
        begin
          m_is_rep1_model[m_cur_state].update(0);
          if match_hist_index = 2 then
          begin
            m_is_rep2_model[m_cur_state].update(1);
            dist := m_match_hist[2];
            m_match_hist[2] := m_match_hist[1];
            m_match_hist[1] := m_match_hist[0];
            m_match_hist[0] := dist;
          end
          else
          begin
            m_is_rep2_model[m_cur_state].update(0);
            dist := m_match_hist[3];
            m_match_hist[3] := m_match_hist[2];
            m_match_hist[2] := m_match_hist[1];
            m_match_hist[1] := m_match_hist[0];
            m_match_hist[0] := dist;
          end;
        end;
        if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
      end;
    end
    else
    begin
      m_is_rep_model[m_cur_state].update(0);
      lzbase.compute_lzx_position_slot(lzdec.m_dist, match_slot, match_extra);

      large_len_sym := -1;
      if lzdec.m_len >= 9 then
      begin
        match_low_sym := 7;
        large_len_sym := lzdec.m_len - 9;
      end
      else
        match_low_sym := lzdec.m_len - 2;

      match_high_sym := match_slot - cLZXLowestUsableMatchSlot;
      main_sym := match_low_sym or (match_high_sym shl 3);
      if not m_main_table.update_sym(cLZXNumSpecialLengths + main_sym) then begin Result := False; Exit; end;

      if large_len_sym >= 0 then
      begin
        if uint(lzdec.m_len) > cMaxMatchLen then
        begin
          if not m_large_len_table[s_ge_lit].update_sym((cMaxMatchLen + 1) - 9) then begin Result := False; Exit; end;
        end
        else
          if not m_large_len_table[s_ge_lit].update_sym(large_len_sym) then begin Result := False; Exit; end;
      end;

      num_extra_bits := g_lzx_position_extra_bits[match_slot];
      if num_extra_bits >= 3 then
        if not m_dist_lsb_table.update_sym(match_extra and 15) then begin Result := False; Exit; end;

      update_match_hist(lzdec.m_dist);
      if m_cur_state < cNumLitStates then m_cur_state := cNumLitStates
      else m_cur_state := cNumLitStates + 3;
    end;
  end;

  m_cur_ofs := uint(lzdec.m_pos) + lzdec_get_len(lzdec);
  Result := True;
end;

// -- encode (output-time symbol emit) ---------------------------------------

function Tstate.encode(var codec: Tsymbol_codec; var lzbase: TCLZBase;
  const dict: Tsearch_accelerator; const lzdec: Tlzdecision): Boolean;
var
  is_match_model_index, lit, rep_lit0, delta_lit: uint;
  match_hist_index: int32;
  match_slot, match_extra, match_low_sym, match_high_sym, main_sym, num_extra_bits: uint;
  large_len_sym: int32;
  s_ge_lit: uint;
  dist, tmp: int32;
begin
  if m_cur_state >= cNumLitStates then s_ge_lit := 1 else s_ge_lit := 0;

  is_match_model_index := m_cur_state;
  if not codec.encode_arith_bit(Ord(lzdec_is_match(lzdec)), m_is_match_model[is_match_model_index]) then begin Result := False; Exit; end;

  if not lzdec_is_match(lzdec) then
  begin
    lit := dict.m_dict[lzdec.m_pos];
    if m_cur_state < cNumLitStates then
    begin
      if not codec.encode_huff(lit, m_lit_table) then begin Result := False; Exit; end;
    end
    else
    begin
      rep_lit0 := dict.m_dict[(lzdec.m_pos - m_match_hist[0]) and int32(dict.m_max_dict_size_mask)];
      delta_lit := rep_lit0 xor lit;
      if not codec.encode_huff(delta_lit, m_delta_lit_table) then begin Result := False; Exit; end;
    end;
    if m_cur_state < 4 then m_cur_state := 0
    else if m_cur_state < 10 then Dec(m_cur_state, 3)
    else Dec(m_cur_state, 6);
  end
  else
  begin
    if lzdec.m_dist < 0 then
    begin
      if not codec.encode_arith_bit(1, m_is_rep_model[m_cur_state]) then begin Result := False; Exit; end;
      match_hist_index := -lzdec.m_dist - 1;

      if match_hist_index = 0 then
      begin
        if not codec.encode_arith_bit(1, m_is_rep0_model[m_cur_state]) then begin Result := False; Exit; end;
        if lzdec.m_len = 1 then
        begin
          if not codec.encode_arith_bit(1, m_is_rep0_single_byte_model[m_cur_state]) then begin Result := False; Exit; end;
          if m_cur_state < cNumLitStates then m_cur_state := 9 else m_cur_state := 11;
        end
        else
        begin
          if not codec.encode_arith_bit(0, m_is_rep0_single_byte_model[m_cur_state]) then begin Result := False; Exit; end;
          if uint(lzdec.m_len) > cMaxMatchLen then
          begin
            if not codec.encode_huff((cMaxMatchLen + 1) - cMinMatchLen, m_rep_len_table[s_ge_lit]) then begin Result := False; Exit; end;
            if not codec.encode_bits(get_huge_match_code_bits(lzdec.m_len), get_huge_match_code_len(lzdec.m_len)) then begin Result := False; Exit; end;
          end
          else
            if not codec.encode_huff(lzdec.m_len - cMinMatchLen, m_rep_len_table[s_ge_lit]) then begin Result := False; Exit; end;
          if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
        end;
      end
      else
      begin
        if not codec.encode_arith_bit(0, m_is_rep0_model[m_cur_state]) then begin Result := False; Exit; end;
        if uint(lzdec.m_len) > cMaxMatchLen then
        begin
          if not codec.encode_huff((cMaxMatchLen + 1) - cMinMatchLen, m_rep_len_table[s_ge_lit]) then begin Result := False; Exit; end;
          if not codec.encode_bits(get_huge_match_code_bits(lzdec.m_len), get_huge_match_code_len(lzdec.m_len)) then begin Result := False; Exit; end;
        end
        else
          if not codec.encode_huff(lzdec.m_len - cMinMatchLen, m_rep_len_table[s_ge_lit]) then begin Result := False; Exit; end;

        if match_hist_index = 1 then
        begin
          if not codec.encode_arith_bit(1, m_is_rep1_model[m_cur_state]) then begin Result := False; Exit; end;
          tmp := m_match_hist[0]; m_match_hist[0] := m_match_hist[1]; m_match_hist[1] := tmp;
        end
        else
        begin
          if not codec.encode_arith_bit(0, m_is_rep1_model[m_cur_state]) then begin Result := False; Exit; end;
          if match_hist_index = 2 then
          begin
            if not codec.encode_arith_bit(1, m_is_rep2_model[m_cur_state]) then begin Result := False; Exit; end;
            dist := m_match_hist[2];
            m_match_hist[2] := m_match_hist[1];
            m_match_hist[1] := m_match_hist[0];
            m_match_hist[0] := dist;
          end
          else
          begin
            if not codec.encode_arith_bit(0, m_is_rep2_model[m_cur_state]) then begin Result := False; Exit; end;
            dist := m_match_hist[3];
            m_match_hist[3] := m_match_hist[2];
            m_match_hist[2] := m_match_hist[1];
            m_match_hist[1] := m_match_hist[0];
            m_match_hist[0] := dist;
          end;
        end;
        if m_cur_state < cNumLitStates then m_cur_state := 8 else m_cur_state := 11;
      end;
    end
    else
    begin
      if not codec.encode_arith_bit(0, m_is_rep_model[m_cur_state]) then begin Result := False; Exit; end;
      lzbase.compute_lzx_position_slot(lzdec.m_dist, match_slot, match_extra);

      large_len_sym := -1;
      if lzdec.m_len >= 9 then
      begin
        match_low_sym := 7;
        large_len_sym := lzdec.m_len - 9;
      end
      else
        match_low_sym := lzdec.m_len - 2;

      match_high_sym := match_slot - cLZXLowestUsableMatchSlot;
      main_sym := match_low_sym or (match_high_sym shl 3);
      if not codec.encode_huff(cLZXNumSpecialLengths + main_sym, m_main_table) then begin Result := False; Exit; end;

      if large_len_sym >= 0 then
      begin
        if uint(lzdec.m_len) > cMaxMatchLen then
        begin
          if not codec.encode_huff((cMaxMatchLen + 1) - 9, m_large_len_table[s_ge_lit]) then begin Result := False; Exit; end;
          if not codec.encode_bits(get_huge_match_code_bits(lzdec.m_len), get_huge_match_code_len(lzdec.m_len)) then begin Result := False; Exit; end;
        end
        else
          if not codec.encode_huff(large_len_sym, m_large_len_table[s_ge_lit]) then begin Result := False; Exit; end;
      end;

      num_extra_bits := g_lzx_position_extra_bits[match_slot];
      if num_extra_bits < 3 then
      begin
        if not codec.encode_bits(match_extra, num_extra_bits) then begin Result := False; Exit; end;
      end
      else
      begin
        if num_extra_bits > 4 then
          if not codec.encode_bits(match_extra shr 4, num_extra_bits - 4) then begin Result := False; Exit; end;
        if not codec.encode_huff(match_extra and 15, m_dist_lsb_table) then begin Result := False; Exit; end;
      end;

      update_match_hist(lzdec.m_dist);
      if m_cur_state < cNumLitStates then m_cur_state := cNumLitStates
      else m_cur_state := cNumLitStates + 3;
    end;
  end;

  m_cur_ofs := uint(lzdec.m_pos) + lzdec_get_len(lzdec);
  Result := True;
end;

function Tstate.encode_eob(var codec: Tsymbol_codec; const dict: Tsearch_accelerator;
  dict_pos: uint): Boolean;
var is_match_model_index: uint;
begin
  is_match_model_index := m_cur_state;
  if not codec.encode_arith_bit(1, m_is_match_model[is_match_model_index]) then begin Result := False; Exit; end;
  if not codec.encode_arith_bit(0, m_is_rep_model[m_cur_state]) then begin Result := False; Exit; end;
  Result := codec.encode_huff(cLZXSpecialCodeEndOfBlockCode, m_main_table);
end;

function Tstate.encode_reset_state_partial(var codec: Tsymbol_codec;
  const dict: Tsearch_accelerator; dict_pos: uint): Boolean;
var is_match_model_index: uint;
begin
  is_match_model_index := m_cur_state;
  if not codec.encode_arith_bit(1, m_is_match_model[is_match_model_index]) then begin Result := False; Exit; end;
  if not codec.encode_arith_bit(0, m_is_rep_model[m_cur_state]) then begin Result := False; Exit; end;
  if not codec.encode_huff(cLZXSpecialCodePartialStateReset, m_main_table) then begin Result := False; Exit; end;
  reset_state_partial;
  Result := True;
end;

procedure Tstate.update_match_hist(match_dist: uint);
begin
  m_match_hist[3] := m_match_hist[2];
  m_match_hist[2] := m_match_hist[1];
  m_match_hist[1] := m_match_hist[0];
  m_match_hist[0] := int32(match_dist);
end;

function Tstate.find_match_dist(match_dist: uint): int32;
var i: uint;
begin
  for i := 0 to cMatchHistSize - 1 do
    if match_dist = uint(m_match_hist[i]) then begin Result := int32(i); Exit; end;
  Result := -1;
end;

procedure Tstate.reset_state_partial;
begin
  m_match_hist[0] := 1; m_match_hist[1] := 1; m_match_hist[2] := 1; m_match_hist[3] := 1;
  m_cur_state := 0;
end;

procedure Tstate.start_of_block(const dict: Tsearch_accelerator; cur_ofs, block_index: uint);
begin
  reset_state_partial;
  m_cur_ofs := cur_ofs;
  m_block_start_dict_ofs := cur_ofs;
end;

procedure Tstate.reset_update_rate;
begin
  m_lit_table.reset_update_rate;
  m_delta_lit_table.reset_update_rate;
  m_main_table.reset_update_rate;
  m_rep_len_table[0].reset_update_rate; m_rep_len_table[1].reset_update_rate;
  m_large_len_table[0].reset_update_rate; m_large_len_table[1].reset_update_rate;
  m_dist_lsb_table.reset_update_rate;
end;

procedure Tstate.reset_tables;
var i: Integer;
begin
  for i := 0 to cNumStates - 1 do
  begin
    m_is_match_model[i].clear;
    m_is_rep_model[i].clear;
    m_is_rep0_model[i].clear;
    m_is_rep0_single_byte_model[i].clear;
    m_is_rep1_model[i].clear;
    m_is_rep2_model[i].clear;
  end;
  m_rep_len_table[0].reset; m_rep_len_table[1].reset;
  m_large_len_table[0].reset; m_large_len_table[1].reset;
  m_main_table.reset;
  m_dist_lsb_table.reset;
  m_lit_table.reset;
  m_delta_lit_table.reset;
end;

procedure Tstate.AssignFrom(const src: Tstate);
begin
  // Plain value fields — bitwise copy is correct.
  m_cur_ofs   := src.m_cur_ofs;
  m_cur_state := src.m_cur_state;
  m_match_hist := src.m_match_hist;
  m_block_start_dict_ofs := src.m_block_start_dict_ofs;

  // Tadaptive_bit_model is a plain uint16 — arrays copy safely by value.
  m_is_match_model            := src.m_is_match_model;
  m_is_rep_model              := src.m_is_rep_model;
  m_is_rep0_model             := src.m_is_rep0_model;
  m_is_rep0_single_byte_model := src.m_is_rep0_single_byte_model;
  m_is_rep1_model             := src.m_is_rep1_model;
  m_is_rep2_model             := src.m_is_rep2_model;

  // Huffman models own heap pointers — MUST deep copy.
  m_lit_table.AssignFrom(src.m_lit_table);
  m_delta_lit_table.AssignFrom(src.m_delta_lit_table);
  m_main_table.AssignFrom(src.m_main_table);
  m_rep_len_table[0].AssignFrom(src.m_rep_len_table[0]);
  m_rep_len_table[1].AssignFrom(src.m_rep_len_table[1]);
  m_large_len_table[0].AssignFrom(src.m_large_len_table[0]);
  m_large_len_table[1].AssignFrom(src.m_large_len_table[1]);
  m_dist_lsb_table.AssignFrom(src.m_dist_lsb_table);
end;

procedure Tstate.FreeModels;
begin
  m_lit_table.clear; m_delta_lit_table.clear; m_main_table.clear;
  m_rep_len_table[0].clear; m_rep_len_table[1].clear;
  m_large_len_table[0].clear; m_large_len_table[1].clear;
  m_dist_lsb_table.clear;
end;

end.
