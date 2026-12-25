unit LZHAM_Comp;

{
  2026-09 changes (everything else is as before):
    * TLZHAMCompParams.m_window_log2 - optional smaller match-finder window
      than the dictionary (0 = dictionary, the old behaviour).
    * TLZHAMBlockCompressor.PrimeHistory - seed the match finder with the
      bytes that precede this compressor's input (used by LZHAM_Parallel).
      Priming caps the probe depth at 24, see prime_history.
    * TLZHAMBlockCompressor.BlockSize - effective block size after clamping.
    * init rejects a compression level > 4 instead of indexing past
      s_level_settings.
}

{$IFDEF FPC}
  {$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}
{$ENDIF}
{$Q-}
{$R-}
{$POINTERMATH ON}

interface

uses
  LZHAM_Types, LZHAM_Checksum, LZHAM_LZBase, LZHAM_SymbolCodec,
  LZHAM_MatchAccel, LZHAM_State, sysutils;

const
  cCompressionLevelFastest = 0;
  cCompressionLevelFaster  = 1;
  cCompressionLevelDefault = 2;
  cCompressionLevelBetter  = 3;
  cCompressionLevelUber    = 4;

  cMaxParseGraphNodes = 3072;

type
  TLZHAMCompParams = record
    m_dict_size_log2: uint;
    m_compression_level: uint;
    m_block_size: uint;
    m_table_max_update_interval: uint;
    m_table_update_interval_slow_rate: uint;
    m_table_update_rate: uint;
    m_max_helper_threads: uint;   // 0/1 = single-threaded match finder
    // NEW (2026-09): size of the match finder's own window, log2. 0 = same as
    // m_dict_size_log2 (the old behaviour). The stream format - position
    // slots, table sizes, what the decoder needs - is still governed by
    // m_dict_size_log2; this only caps how far back THIS compressor searches
    // and therefore how much memory it allocates (window + 8*window bytes of
    // tree nodes). The parallel compressor uses it so that each chunk job
    // only allocates what its prime+chunk actually needs.
    m_window_log2: uint;
  end;

function LZHAM_CompressMemory(const params: TLZHAMCompParams;
  pIn: puint8; in_size: NativeUInt;
  out outBuf: TBytes; out out_len: NativeUInt): Boolean;

type
  TLZHAMBlockCompressor = class
  private
    FComp: Pointer;
  public
    constructor Create;
    destructor Destroy; override;
    function Init(const params: TLZHAMCompParams): Boolean;
    procedure ResetOutput;
    // NEW: feed bytes into the match finder's history WITHOUT emitting
    // anything - the same thing the reference does with seed bytes
    // (lzcompressor::init_seed_bytes). Call right after Init, before the
    // first CompressBlock. Later blocks may then reference these bytes; the
    // decoder must already hold them in its window (true when they are the
    // bytes that immediately precede this compressor's input in the stream).
    function PrimeHistory(pBuf: puint8; buf_len: NativeUInt): Boolean;
    function CompressBlock(pBuf: puint8; buf_len: uint): Boolean;
    function SendFinalBlock: Boolean;
    function OutputPtr: puint8;
    function OutputLen: NativeUInt;
    function BlockSize: uint;
  end;

implementation

type
  Tcomp_settings = record
    m_fast_bytes: uint;
    m_match_accel_max_matches_per_probe: uint;
    m_match_accel_max_probes: uint;
  end;

const
  s_level_settings: array[0..4] of Tcomp_settings = (
    (m_fast_bytes: 8;  m_match_accel_max_matches_per_probe: 1;          m_match_accel_max_probes: 2),
    (m_fast_bytes: 24; m_match_accel_max_matches_per_probe: 6;          m_match_accel_max_probes: 12),
    (m_fast_bytes: 32; m_match_accel_max_matches_per_probe: cUINT32_MAX; m_match_accel_max_probes: 16),
    (m_fast_bytes: 48; m_match_accel_max_matches_per_probe: cUINT32_MAX; m_match_accel_max_probes: 32),
    (m_fast_bytes: 64; m_match_accel_max_matches_per_probe: cUINT32_MAX; m_match_accel_max_probes: cMatchAccelMaxSupportedProbes)
  );

  UINT_MAX = cUINT32_MAX;

type
  Tnode_state = record
    m_lzdec: Tlzdecision;
    m_saved_ofs:   uint;
    m_saved_state: uint;
    m_saved_hist:  array[0..cMatchHistSize-1] of int32;
    m_total_cost:  bit_cost_t;
    m_total_complexity: uint;
    m_parent_index: int32;
  end;
  Pnode_state = ^Tnode_state;

  Tparse_thread = record
    m_start_ofs: uint;
    m_bytes_to_match: uint;
    m_bytes_actually_parsed: uint;
    m_parse_early_out_thresh: uint;
    m_failed: Boolean;
    m_emit_decisions_backwards: Boolean;
    m_issue_reset_state_partial: Boolean;
    m_nodes: array of Tnode_state;
    m_best_decisions: array of Tlzdecision;
    m_best_count: NativeUInt;
  end;

  TLZCompressor = record
    m_params: TLZHAMCompParams;
    m_settings: Tcomp_settings;
    m_base: TCLZBase;
    m_accel: Tsearch_accelerator;
    m_state: Tstate;
    m_start_of_block_state: Tstate;
    m_fast_bytes: uint;
    m_block_index: uint;
    m_step: uint;
    m_src_adler32: uint32;
    m_block_start_dict_ofs: uint;
    m_comp: TBytes;
    m_comp_len: NativeUInt;
    m_codec: Tsymbol_codec;
    m_parse: Tparse_thread;

    function init(const params: TLZHAMCompParams): Boolean;
    function optimal_parse: Boolean;
    function code_decision(const lzdec: Tlzdecision; var cur_ofs, bytes_to_match: uint): Boolean;
    function compress_block_internal(pBuf: puint8; buf_len: uint): Boolean;
    function prime_history(pBuf: puint8; buf_len: NativeUInt): Boolean;
    function send_final_block: Boolean;
    procedure append_codec_output;
    procedure FreeAll;
  end;

const
  LZHAM_DEFAULT_TABLE_UPDATE_RATE = 8;
  cMFWindow = 1024 * 1024;   // match finder window per add_bytes_begin

function umin(a, b: uint): uint; inline;
begin if a < b then Result := a else Result := b; end;
function umax(a, b: uint): uint; inline;
begin if a > b then Result := a else Result := b; end;
function uclamp(v, lo, hi: uint): uint; inline;
begin if v < lo then Result := lo else if v > hi then Result := hi else Result := v; end;

procedure SavePartial(const s: Tstate; var n: Tnode_state); inline;
var i: Integer;
begin
  n.m_saved_ofs := s.m_cur_ofs;
  n.m_saved_state := s.m_cur_state;
  for i := 0 to cMatchHistSize - 1 do n.m_saved_hist[i] := s.m_match_hist[i];
end;

procedure RestorePartial(var s: Tstate; const n: Tnode_state); inline;
var i: Integer;
begin
  s.m_cur_ofs := n.m_saved_ofs;
  s.m_cur_state := n.m_saved_state;
  for i := 0 to cMatchHistSize - 1 do s.m_match_hist[i] := n.m_saved_hist[i];
end;

function TLZCompressor.init(const params: TLZHAMCompParams): Boolean;
var
  dict_size, window_log2, window_size, accel_flags, max_block_size: uint;
  max_update_interval, update_interval_slow_rate, rate: uint;
begin
  m_params := params;
  m_block_index := 0;
  m_step := 0;
  m_src_adler32 := cInitAdler32;
  m_comp_len := 0;
  SetLength(m_comp, 0);

  if (params.m_dict_size_log2 < cMinDictSizeLog2) or
     (params.m_dict_size_log2 > cMaxDictSizeLog2) then
  begin Result := False; Exit; end;

  if params.m_compression_level > cCompressionLevelUber then
  begin Result := False; Exit; end;

  m_settings := s_level_settings[params.m_compression_level];
  m_fast_bytes := m_settings.m_fast_bytes;

  dict_size := uint32(1) shl params.m_dict_size_log2;

  // Match-finder window: never larger than the dictionary (the decoder could
  // not follow a longer distance), and not smaller than the minimum.
  window_log2 := params.m_window_log2;
  if (window_log2 = 0) or (window_log2 > params.m_dict_size_log2) then
    window_log2 := params.m_dict_size_log2;
  if window_log2 < cMinDictSizeLog2 then window_log2 := cMinDictSizeLog2;
  m_params.m_window_log2 := window_log2;
  window_size := uint32(1) shl window_log2;

  // Blocks must fit comfortably in the match finder's window.
  max_block_size := window_size div 8;
  if m_params.m_block_size > max_block_size then m_params.m_block_size := max_block_size;
  if m_params.m_block_size = 0 then m_params.m_block_size := umin(512*1024, max_block_size);

  // Position slots / table sizes follow the DICTIONARY size (stream format).
  m_base.init(params.m_dict_size_log2);

  accel_flags := cFlagDeterministic;
  if params.m_compression_level > cCompressionLevelFastest then
    accel_flags := accel_flags or cFlagHash24 or cFlagLen2Matches;

  // Helper threads go to the match finder. The optimal parse is still
  // single-threaded here, so unlike the reference (which splits helpers
  // between parse jobs and the match finder) every helper lands on the match
  // finder, which is where the bulk of the time goes anyway.
  if not m_accel.init(@m_base, window_size,
    m_settings.m_match_accel_max_matches_per_probe, False,
    m_settings.m_match_accel_max_probes, accel_flags,
    params.m_max_helper_threads) then
  begin Result := False; Exit; end;

  // FIX F: derive the adaptive-table update schedule exactly the way the
  // DECOMPRESSOR does (lzham_lzcomp.cpp create_internal_init_params, and
  // LZHAM_Decomp / LZHAM_StreamDecomp). Previously these were passed straight
  // through as 0, so the encoder ran init2() with max_update_interval = 0 and
  // adapt_rate = 0 (falling back to 16/16 inside init2/update_tables) while
  // any decoder derived 64/64 from the default table_update_rate of 8. The
  // two sides then rebuilt their Huffman tables on DIFFERENT schedules: the
  // stream decoded correctly for the first forced cycle (~16 symbols) and
  // desynced at the first adaptive update. Every compressed block was
  // undecodable; only raw-block fallbacks survived.
  max_update_interval := m_params.m_table_max_update_interval;
  update_interval_slow_rate := m_params.m_table_update_interval_slow_rate;
  if (max_update_interval = 0) and (update_interval_slow_rate = 0) then
  begin
    rate := m_params.m_table_update_rate;
    if rate = 0 then rate := LZHAM_DEFAULT_TABLE_UPDATE_RATE;
    rate := uclamp(rate, 1, LZHAM_FASTEST_TABLE_UPDATE_RATE) - 1;
    max_update_interval       := g_table_update_settings[rate].m_max_update_interval;
    update_interval_slow_rate := g_table_update_settings[rate].m_slow_rate;
  end;

  if not m_state.init(m_base, max_update_interval,
    update_interval_slow_rate) then
  begin Result := False; Exit; end;

  SetLength(m_parse.m_nodes, cMaxParseGraphNodes + 1);
  Result := True;
end;

procedure ClearNodeState(var n: Tnode_state); inline;
begin
  n.m_total_cost := cBitCostMax;
  n.m_total_complexity := UINT_MAX;
  n.m_parent_index := -1;
end;

function TLZCompressor.optimal_parse: Boolean;
var
  bytes_to_parse, lookahead_start_ofs: uint;
  cur_dict_ofs, cur_lookahead_ofs, cur_node_index: uint;
  max_node_in_graph: uint;
  max_admissable_match_len, find_dict_size: uint;
  cur_node_total_cost: bit_cost_t;
  cur_node_total_complexity: uint;
  lit_pred0, is_match_model_index: uint;
  match_hist_max_len, match_hist_min_match_len: uint;
  rep_match_index, hist_match_len, dist, comp_pos: uint;
  l: uint;
  rep_match_total_complexity: uint;
  rep_match_total_cost, match_total_cost, lit_total_cost, lit_cost: bit_cost_t;
  max_match_len, num_full_matches: uint;
  len2_match_dist, min_truncate_match_len, prev_max_match_len: uint;
  full_match_index, start_len, end_len, match_dist, match_complexity: uint;
  match_total_complexity, lit_total_complexity: uint;
  pMatch: Pdict_match;
  pLookahead, pComp: puint8;
  i: uint;
  lzdec_bitcosts: array[0..cMaxMatchLen] of bit_cost_t;
  match_lens: array[0..cMatchAccelMaxSupportedProbes-1] of uint;
  match_distances: array[0..cMatchAccelMaxSupportedProbes-1] of uint;
  node_index: int32;
  guard: uint;
  cost: bit_cost_t;
begin
  m_parse.m_failed := False;
  m_parse.m_emit_decisions_backwards := True;

  bytes_to_parse := m_parse.m_bytes_to_match;

  // FIX A: the whole working range must be reset before every parse. The old
  // code cleared node 0 here and nodes 0..max_node_in_graph at the END, so on
  // the very first parse nodes 1..N still held the SetLength zero-fill, where
  // m_total_cost = 0 is the *best possible* cost. No candidate could ever beat
  // it, nothing was ever written, max_node_in_graph stayed 0, and the graph
  // remained poisoned for the life of the compressor.
  for i := 0 to bytes_to_parse do
    ClearNodeState(m_parse.m_nodes[i]);

  m_parse.m_nodes[0].m_total_cost := 0;
  m_parse.m_nodes[0].m_total_complexity := 0;
  m_parse.m_nodes[0].m_parent_index := -1;

  lookahead_start_ofs := m_accel.get_lookahead_pos and m_accel.get_max_dict_size_mask;

  cur_dict_ofs := m_parse.m_start_ofs;
  cur_lookahead_ofs := cur_dict_ofs - lookahead_start_ofs;
  cur_node_index := 0;
  max_node_in_graph := 0;

  while cur_node_index < bytes_to_parse do
  begin
    if (cur_node_index >= m_parse.m_parse_early_out_thresh) and
       (cur_node_index = max_node_in_graph) then
      Break;

    max_admissable_match_len := umin(cMaxMatchLen, bytes_to_parse - cur_node_index);
    find_dict_size := m_accel.m_cur_dict_size + cur_lookahead_ofs;

    if cur_node_index <> 0 then
    begin
      RestorePartial(m_state, m_parse.m_nodes[cur_node_index]);
      state_base_partial_advance(m_state.m_cur_state, m_state.m_match_hist,
        m_state.m_cur_ofs, m_parse.m_nodes[cur_node_index].m_lzdec);
    end;

    cur_node_total_cost := m_parse.m_nodes[cur_node_index].m_total_cost;
    cur_node_total_complexity := m_parse.m_nodes[cur_node_index].m_total_complexity;

    lit_pred0 := m_state.get_pred_char(m_accel, cur_dict_ofs, 1);
    is_match_model_index := m_state.m_cur_state;

    pLookahead := @m_accel.m_dict[cur_dict_ofs];

    match_hist_max_len := 0;
    match_hist_min_match_len := 1;
    for rep_match_index := 0 to cMatchHistSize - 1 do
    begin
      hist_match_len := 0;
      dist := uint(m_state.m_match_hist[rep_match_index]);
      if dist <= find_dict_size then
      begin
        comp_pos := (m_accel.m_lookahead_pos + cur_lookahead_ofs - dist) and m_accel.m_max_dict_size_mask;
        pComp := @m_accel.m_dict[comp_pos];
        while hist_match_len < max_admissable_match_len do
        begin
          if pComp[hist_match_len] <> pLookahead[hist_match_len] then Break;
          Inc(hist_match_len);
        end;
      end;

      if hist_match_len >= match_hist_min_match_len then
      begin
        match_hist_max_len := umax(match_hist_max_len, hist_match_len);
        m_state.get_rep_match_costs(cur_dict_ofs, @lzdec_bitcosts[0],
          rep_match_index, match_hist_min_match_len, hist_match_len, is_match_model_index);

        rep_match_total_complexity := cur_node_total_complexity + (cRep0Complexity + rep_match_index);
        for l := match_hist_min_match_len to hist_match_len do
        begin
          rep_match_total_cost := cur_node_total_cost + lzdec_bitcosts[l];
          with m_parse.m_nodes[cur_node_index + l] do
          begin
            if (rep_match_total_cost > m_total_cost) or
               ((rep_match_total_cost = m_total_cost) and (rep_match_total_complexity >= m_total_complexity)) then
              Continue;
            m_total_cost := rep_match_total_cost;
            m_total_complexity := rep_match_total_complexity;
            m_parent_index := int32(cur_node_index);
            SavePartial(m_state, m_parse.m_nodes[cur_node_index + l]);
            m_lzdec.m_pos := int32(cur_dict_ofs);
            m_lzdec.m_len := int32(l);
            m_lzdec.m_dist := -(int32(rep_match_index) + 1);
          end;
          if (cur_node_index + l) > max_node_in_graph then max_node_in_graph := cur_node_index + l;
        end;
      end;
      match_hist_min_match_len := cMinMatchLen;
    end;

    max_match_len := match_hist_max_len;

    if max_match_len >= m_fast_bytes then
    begin
      Inc(cur_dict_ofs, max_match_len);
      Inc(cur_lookahead_ofs, max_match_len);
      Inc(cur_node_index, max_match_len);
      Continue;
    end;

    if max_admissable_match_len >= cMinMatchLen then
    begin
      num_full_matches := 0;

      if match_hist_max_len < 2 then
      begin
        len2_match_dist := m_accel.get_len2_match(cur_lookahead_ofs);
        if len2_match_dist <> 0 then
        begin
          cost := m_state.get_len2_match_cost(m_base, cur_dict_ofs, len2_match_dist, is_match_model_index);
          match_total_cost := cur_node_total_cost + cost;
          match_total_complexity := cur_node_total_complexity + cShortMatchComplexity;
          with m_parse.m_nodes[cur_node_index + 2] do
          begin
            if (match_total_cost < m_total_cost) or
               ((match_total_cost = m_total_cost) and (match_total_complexity < m_total_complexity)) then
            begin
              m_total_cost := match_total_cost;
              m_total_complexity := match_total_complexity;
              m_parent_index := int32(cur_node_index);
              SavePartial(m_state, m_parse.m_nodes[cur_node_index + 2]);
              m_lzdec.m_pos := int32(cur_dict_ofs);
              m_lzdec.m_len := 2;
              m_lzdec.m_dist := int32(len2_match_dist);
              if (cur_node_index + 2) > max_node_in_graph then max_node_in_graph := cur_node_index + 2;
            end;
          end;
          max_match_len := 2;
        end;
      end;

      min_truncate_match_len := max_match_len;

      pMatch := m_accel.find_matches(cur_lookahead_ofs);
      if pMatch <> nil then
      begin
        while True do
        begin
          l := (pMatch^.m_len + 2);
          l := umin(l, max_admissable_match_len);
          if l > max_match_len then
          begin
            max_match_len := l;
            match_lens[num_full_matches] := l;
            match_distances[num_full_matches] := pMatch^.m_dist and $7FFFFFFF;
            Inc(num_full_matches);
            // FIX D: num_full_matches is bounded by m_max_probes in practice,
            // but a corrupt/oversized match list would walk off the two fixed
            // arrays. Stop at capacity.
            if num_full_matches >= uint(cMatchAccelMaxSupportedProbes) then Break;
          end;
          if (int32(pMatch^.m_dist) < 0) then Break;
          Inc(pMatch);
        end;
      end;

      if num_full_matches <> 0 then
      begin
        prev_max_match_len := umax(1, min_truncate_match_len);
        for full_match_index := 0 to num_full_matches - 1 do
        begin
          start_len := prev_max_match_len + 1;
          end_len := match_lens[full_match_index];
          match_dist := match_distances[full_match_index];

          m_state.get_full_match_costs(m_base, cur_dict_ofs, @lzdec_bitcosts[0],
            match_dist, start_len, end_len, is_match_model_index);

          for l := start_len to end_len do
          begin
            if l >= cLongMatchComplexityLenThresh then match_complexity := cLongMatchComplexity
            else match_complexity := cShortMatchComplexity;

            match_total_cost := cur_node_total_cost + lzdec_bitcosts[l];
            match_total_complexity := cur_node_total_complexity + match_complexity;

            with m_parse.m_nodes[cur_node_index + l] do
            begin
              if (match_total_cost > m_total_cost) or
                 ((match_total_cost = m_total_cost) and (match_total_complexity >= m_total_complexity)) then
                Continue;
              m_total_cost := match_total_cost;
              m_total_complexity := match_total_complexity;
              m_parent_index := int32(cur_node_index);
              SavePartial(m_state, m_parse.m_nodes[cur_node_index + l]);
              m_lzdec.m_pos := int32(cur_dict_ofs);
              m_lzdec.m_len := int32(l);
              m_lzdec.m_dist := int32(match_dist);
            end;
            if (cur_node_index + l) > max_node_in_graph then max_node_in_graph := cur_node_index + l;
          end;
          prev_max_match_len := end_len;
        end;
      end;
    end;

    if max_match_len >= m_fast_bytes then
    begin
      Inc(cur_dict_ofs, max_match_len);
      Inc(cur_lookahead_ofs, max_match_len);
      Inc(cur_node_index, max_match_len);
      Continue;
    end;

    lit_cost := m_state.get_lit_cost(m_base, m_accel, cur_dict_ofs, lit_pred0, is_match_model_index);
    lit_total_cost := cur_node_total_cost + lit_cost;
    lit_total_complexity := cur_node_total_complexity + cLitComplexity;
    with m_parse.m_nodes[cur_node_index + 1] do
    begin
      if (lit_total_cost < m_total_cost) or
         ((lit_total_cost = m_total_cost) and (lit_total_complexity < m_total_complexity)) then
      begin
        m_total_cost := lit_total_cost;
        m_total_complexity := lit_total_complexity;
        m_parent_index := int32(cur_node_index);
        SavePartial(m_state, m_parse.m_nodes[cur_node_index + 1]);
        m_lzdec.m_pos := int32(cur_dict_ofs);
        m_lzdec.m_len := 0;
        m_lzdec.m_dist := 0;
        if (cur_node_index + 1) > max_node_in_graph then max_node_in_graph := cur_node_index + 1;
      end;
    end;

    Inc(cur_dict_ofs);
    Inc(cur_lookahead_ofs);
    Inc(cur_node_index);
  end;

  m_parse.m_bytes_actually_parsed := cur_node_index;

  // FIX B: walk the parents back to node 0. The old loop had no guard: a node
  // whose m_parent_index pointed at itself, or forwards, looped forever while
  // writing past m_best_decisions (SetLength was only cur_node_index+1) with
  // range checks off - an unbounded heap overwrite.
  SetLength(m_parse.m_best_decisions, cur_node_index + 2);
  m_parse.m_best_count := 0;

  if cur_node_index = 0 then
  begin
    // Nothing was parsed - emit nothing rather than a bogus zeroed decision.
    Result := True;
    Exit;
  end;

  node_index := int32(cur_node_index);
  guard := 0;
  while node_index > 0 do
  begin
    if (uint(node_index) > bytes_to_parse) or
       (m_parse.m_nodes[node_index].m_parent_index >= node_index) or
       (guard > bytes_to_parse) then
    begin
      // Broken graph - refuse rather than corrupt memory.
      m_parse.m_failed := True;
      Result := False;
      Exit;
    end;
    m_parse.m_best_decisions[m_parse.m_best_count] := m_parse.m_nodes[node_index].m_lzdec;
    Inc(m_parse.m_best_count);
    Inc(guard);
    node_index := m_parse.m_nodes[node_index].m_parent_index;
  end;

  Result := True;
end;

function TLZCompressor.code_decision(const lzdec: Tlzdecision;
  var cur_ofs, bytes_to_match: uint): Boolean;
var len: uint;
begin
  len := lzdec_get_len(lzdec);
  // FIX C: bytes_to_match is UNSIGNED. If the recovered decisions ever total
  // more than what is left, this wrapped to ~4e9 and the enclosing
  // "while bytes_to_match <> 0" loop ran essentially forever - every turn
  // pushing symbols into m_output_syms / m_arith_output_buf, both of which
  // grow by DOUBLING. That is the other route to runaway RAM.
  if len > bytes_to_match then begin Result := False; Exit; end;
  if not m_state.encode(m_codec, m_base, m_accel, lzdec) then
  begin Result := False; Exit; end;
  Inc(cur_ofs, len);
  Dec(bytes_to_match, len);
  Inc(m_step);
  Result := True;
end;

procedure TLZCompressor.append_codec_output;
var need: NativeUInt;
begin
  need := m_comp_len + m_codec.m_output_buf_len;
  if need > NativeUInt(Length(m_comp)) then
    SetLength(m_comp, need + (need div 2) + 4096);
  if m_codec.m_output_buf_len > 0 then
    Move(m_codec.m_output_buf[0], m_comp[m_comp_len], m_codec.m_output_buf_len);
  Inc(m_comp_len, m_codec.m_output_buf_len);
end;

// Seed the match finder with history (reference: init_seed_bytes). Nothing is
// coded and neither the models nor the running adler32 are touched.
function TLZCompressor.prime_history(pBuf: puint8; buf_len: NativeUInt): Boolean;
const
  cPrimeMaxProbes = 24;
var
  step, n: NativeUInt;
  saved_probes: uint;
begin
  Result := True;
  if (pBuf = nil) or (buf_len = 0) then Exit;

  // Only the last (window - one match-finder window) bytes can ever be
  // referenced; skip anything older instead of hashing it for nothing.
  step := umin(cMFWindow, m_params.m_block_size);
  if step = 0 then step := 4096;
  n := (uint32(1) shl m_params.m_window_log2);
  if n > step then n := n - step else n := n div 2;
  if buf_len > n then
  begin
    Inc(pBuf, buf_len - n);
    buf_len := n;
  end;

  // Inserting history into the match finder's trees costs a full search per
  // position, and nothing found during priming is used. Capping the probe
  // depth for these positions makes priming much cheaper (measured with the
  // reference codec on a 60 MB corpus, 16 MB chunks/16 MB prime: probes 128
  // -> 24 cut the time 7% for +0.05% size; at 8 probes -26% for +0.3%).
  saved_probes := m_accel.m_max_probes;
  if m_accel.m_max_probes > cPrimeMaxProbes then m_accel.m_max_probes := cPrimeMaxProbes;
  try
    while buf_len > 0 do
    begin
      n := buf_len;
      if n > step then n := step;
      if not m_accel.add_bytes_begin(uint(n), pBuf) then begin Result := False; Exit; end;
      m_accel.add_bytes_end;
      m_accel.advance_bytes(uint(n));
      Inc(pBuf, n);
      Dec(buf_len, n);
    end;
  finally
    m_accel.m_max_probes := saved_probes;
  end;
end;

function TLZCompressor.compress_block_internal(pBuf: puint8; buf_len: uint): Boolean;
var
  cur_dict_ofs, bytes_to_match, total_bytes_parsed: uint;
  saved: Tnode_state;
  i: NativeInt;
  compressed_size: NativeUInt;
  pSrc: puint8;
  k: uint;
  buf_len0, buf_len1, buf_len2: uint;
  win_ofs, win_len: uint;
begin
  m_start_of_block_state.AssignFrom(m_state);

  if not m_codec.start_encoding((buf_len * 9) div 8 + 64) then begin Result := False; Exit; end;
  if not m_codec.encode_bits(cCompBlock, cBlockHeaderBits) then begin Result := False; Exit; end;
  if not m_codec.encode_arith_init then begin Result := False; Exit; end;

  m_src_adler32 := LZHAM_adler32(pBuf, buf_len, m_src_adler32);

  win_ofs := 0;
  cur_dict_ofs := 0;
  while win_ofs < buf_len do
  begin
    win_len := buf_len - win_ofs;
    if win_len > cMFWindow then win_len := cMFWindow;

    if not m_accel.add_bytes_begin(win_len, pBuf + win_ofs) then begin Result := False; Exit; end;

    m_block_start_dict_ofs := m_accel.get_lookahead_pos and (m_accel.get_max_dict_size_mask);
    cur_dict_ofs := m_block_start_dict_ofs;
    bytes_to_match := win_len;

    if win_ofs = 0 then
    begin
      m_state.start_of_block(m_accel, cur_dict_ofs, m_block_index);
      if not m_codec.encode_bits(0, cBlockFlushTypeBits) then begin Result := False; Exit; end;
    end;

    while bytes_to_match <> 0 do
    begin
      SavePartial(m_state, saved);

      m_parse.m_start_ofs := cur_dict_ofs;
      m_parse.m_bytes_to_match := umin(bytes_to_match, cMaxParseGraphNodes);
      m_parse.m_parse_early_out_thresh := UINT_MAX;
      m_parse.m_bytes_actually_parsed := 0;
      m_parse.m_issue_reset_state_partial := False;
      m_state.m_cur_ofs := cur_dict_ofs;

      if not optimal_parse then begin Result := False; Exit; end;

      RestorePartial(m_state, saved);

      total_bytes_parsed := 0;
      if m_parse.m_best_count > 0 then
      begin
        i := NativeInt(m_parse.m_best_count) - 1;
        while i >= 0 do
        begin
          if not code_decision(m_parse.m_best_decisions[i], cur_dict_ofs, bytes_to_match) then
          begin Result := False; Exit; end;
          Inc(total_bytes_parsed, lzdec_get_len(m_parse.m_best_decisions[i]));
          Dec(i);
        end;
      end;

      // FIX C (cont): without forward progress this loop never ends.
      if total_bytes_parsed = 0 then begin Result := False; Exit; end;

      m_accel.advance_bytes(total_bytes_parsed);
    end;

    m_accel.add_bytes_end;
    Inc(win_ofs, win_len);
  end;

  if not m_state.encode_eob(m_codec, m_accel, cur_dict_ofs) then begin Result := False; Exit; end;
  if not m_codec.stop_encoding(True) then begin Result := False; Exit; end;

  compressed_size := m_codec.m_output_buf_len;

  if compressed_size >= buf_len then
  begin
    m_state.AssignFrom(m_start_of_block_state);
    m_codec.reset;
    if not m_codec.start_encoding(buf_len + 16) then begin Result := False; Exit; end;
    if not m_codec.encode_bits(cRawBlock, cBlockHeaderBits) then begin Result := False; Exit; end;
    if not m_codec.encode_bits(buf_len - 1, 24) then begin Result := False; Exit; end;
    buf_len0 := (buf_len - 1) and $FF;
    buf_len1 := ((buf_len - 1) shr 8) and $FF;
    buf_len2 := ((buf_len - 1) shr 16) and $FF;
    if not m_codec.encode_bits((buf_len0 xor buf_len1) xor buf_len2, 8) then begin Result := False; Exit; end;
    if not m_codec.encode_align_to_byte then begin Result := False; Exit; end;
    pSrc := pBuf;
    for k := 0 to buf_len - 1 do
    begin
      if not m_codec.encode_bits(pSrc^, 8) then begin Result := False; Exit; end;
      Inc(pSrc);
    end;
    if not m_codec.stop_encoding(True) then begin Result := False; Exit; end;
  end;

  append_codec_output;
  Inc(m_block_index);
  Result := True;
end;

function TLZCompressor.send_final_block: Boolean;
begin
  if not m_codec.start_encoding(16) then begin Result := False; Exit; end;
  if not m_codec.encode_bits(cEOFBlock, cBlockHeaderBits) then begin Result := False; Exit; end;
  if not m_codec.encode_align_to_byte then begin Result := False; Exit; end;
  if not m_codec.encode_bits(m_src_adler32, 32) then begin Result := False; Exit; end;
  if not m_codec.stop_encoding(True) then begin Result := False; Exit; end;
  append_codec_output;
  Inc(m_block_index);
  Result := True;
end;

function LZHAM_CompressMemory(const params: TLZHAMCompParams;
  pIn: puint8; in_size: NativeUInt;
  out outBuf: TBytes; out out_len: NativeUInt): Boolean;
var
  comp: TLZCompressor;
  ofs, chunk: NativeUInt;
begin
  out_len := 0;
  SetLength(outBuf, 0);
  Result := False;

  FillChar(comp, SizeOf(comp), 0);
  if not comp.init(params) then Exit;
  try
    ofs := 0;
    while ofs < in_size do
    begin
      chunk := in_size - ofs;
      if chunk > comp.m_params.m_block_size then chunk := comp.m_params.m_block_size;
      if not comp.compress_block_internal(pIn + ofs, uint(chunk)) then Exit;
      Inc(ofs, chunk);
    end;

    if not comp.send_final_block then Exit;

    SetLength(outBuf, comp.m_comp_len);
    if comp.m_comp_len > 0 then
      Move(comp.m_comp[0], outBuf[0], comp.m_comp_len);
    out_len := comp.m_comp_len;
    Result := True;
  finally
    comp.FreeAll;
  end;
end;

procedure TLZCompressor.FreeAll;
begin
  m_state.FreeModels;
  m_start_of_block_state.FreeModels;

  // deinit also shuts down and frees the match-finder thread pool.
  m_accel.deinit;

  SetLength(m_parse.m_nodes,           0);
  SetLength(m_parse.m_best_decisions,  0);

  m_codec.reset;
  SetLength(m_codec.m_output_buf,       0);
  SetLength(m_codec.m_arith_output_buf, 0);
  SetLength(m_codec.m_output_syms,      0);

  SetLength(m_comp, 0);
  m_comp_len := 0;
end;

type
  PLZCompressor = ^TLZCompressor;

constructor TLZHAMBlockCompressor.Create;
begin
  inherited Create;
  New(PLZCompressor(FComp));
  // FIX E: New() initialises MANAGED fields only (dynamic arrays -> nil). Every
  // raw pointer in this record - m_sym_freq / m_initial_sym_freq / m_codes /
  // m_code_sizes / m_pDecode_tables inside each of the 16 Huffman models, in
  // m_state and m_start_of_block_state - is left as heap garbage, and
  // init2() immediately FreeMem()s them. That is the same wild-free that
  // shredded the allocator on the decode side. Zeroing the whole record is
  // safe here precisely because New() has only just produced it and no
  // managed field can yet hold a live reference.
  FillChar(PLZCompressor(FComp)^, SizeOf(TLZCompressor), 0);
end;

destructor TLZHAMBlockCompressor.Destroy;
begin
  if FComp <> nil then
  begin
    PLZCompressor(FComp)^.FreeAll;
    Dispose(PLZCompressor(FComp));
    FComp := nil;
  end;
  inherited Destroy;
end;

function TLZHAMBlockCompressor.Init(const params: TLZHAMCompParams): Boolean;
begin
  Result := PLZCompressor(FComp)^.init(params);
end;

procedure TLZHAMBlockCompressor.ResetOutput;
begin
  PLZCompressor(FComp)^.m_comp_len := 0;
end;

function TLZHAMBlockCompressor.PrimeHistory(pBuf: puint8; buf_len: NativeUInt): Boolean;
begin
  Result := PLZCompressor(FComp)^.prime_history(pBuf, buf_len);
end;

function TLZHAMBlockCompressor.CompressBlock(pBuf: puint8; buf_len: uint): Boolean;
begin
  Result := PLZCompressor(FComp)^.compress_block_internal(pBuf, buf_len);
end;

function TLZHAMBlockCompressor.SendFinalBlock: Boolean;
begin
  Result := PLZCompressor(FComp)^.send_final_block;
end;

function TLZHAMBlockCompressor.OutputPtr: puint8;
begin
  if Length(PLZCompressor(FComp)^.m_comp) > 0 then
    Result := @PLZCompressor(FComp)^.m_comp[0]
  else
    Result := nil;
end;

function TLZHAMBlockCompressor.OutputLen: NativeUInt;
begin
  Result := PLZCompressor(FComp)^.m_comp_len;
end;

function TLZHAMBlockCompressor.BlockSize: uint;
begin
  Result := PLZCompressor(FComp)^.m_params.m_block_size;
end;

end.
