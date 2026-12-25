unit LZHAM_Decomp;
{
  LZHAM_Decomp.pas

  Ported from lzham_lzdecomp.cpp (the coroutine decompress<>() template),
  restructured as a LINEAR unbuffered decoder (Path 1: the symbol codec pulls
  input via its need-bytes callback, so no coroutine state machine is needed).

  SCOPE OF THIS UNIT:
    - UNBUFFERED whole-buffer decode: entire compressed input in memory, entire
      decompressed output in one caller buffer. dst_ofs never wraps the dict;
      no LZHAM_FLUSH_DICT_TO_OUTPUT_BUFFER, no dict_size_mask wrap.
      dict_size_mask = UINT_MAX in unbuffered mode (per the reference).
    - Comp / Raw / Sync / EOF block types.
    - Regular + delta literals, rep matches (rep0/1/2/3, rep0-len1), full
      matches with LZX slot distance decode, huge match lengths.
    - Trailing adler32 read + optional verify.

  NOT YET PORTED (add later if needed):
    - Buffered/streaming output (dict ring buffer + flush coroutine).
    - zlib-stream header path (LZHAM_DECOMP_FLAG_READ_ZLIB_STREAM).
    - Seed bytes.

  The whole compressed stream must be supplied up front; eof_flag=True so the
  codec never invokes the callback. We still pass a callback that reports EOF.

  Byte-exact fidelity. Overflow/range checks OFF.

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
  LZHAM_Types, LZHAM_Checksum, LZHAM_PrefixCoding, LZHAM_SymbolCodec;

type
  TLZHAMDecompStatus = (
    LZHAM_DEC_SUCCESS,
    LZHAM_DEC_FAILED_INITIALIZING,
    LZHAM_DEC_FAILED_BAD_SYNC_BLOCK,
    LZHAM_DEC_FAILED_BAD_RAW_BLOCK,
    LZHAM_DEC_FAILED_BAD_CODE,
    LZHAM_DEC_FAILED_ADLER32,
    LZHAM_DEC_FAILED_DEST_BUF_TOO_SMALL,
    LZHAM_DEC_FAILED_EXPECTED_MORE_RAW_BYTES
  );

  TLZHAMDecompParams = record
    m_dict_size_log2: uint;               // 15..29
    m_table_update_rate: uint;            // 0 => default; 1..LZHAM_FASTEST_TABLE_UPDATE_RATE
    m_table_max_update_interval: uint;    // 0 => derive from rate
    m_table_update_interval_slow_rate: uint;
    m_compute_adler32: Boolean;           // verify trailing checksum
  end;

// Unbuffered whole-buffer decompress.
//   pIn / in_size    : entire compressed stream.
//   pOut / out_cap   : caller-provided output buffer and its capacity.
//   out_written      : bytes actually produced.
//   out_adler32      : the stream's stored adler32 (and, if computing, verified).
function LZHAM_DecompressMemory(const params: TLZHAMDecompParams;
  pIn: puint8; in_size: NativeUInt;
  pOut: puint8; out_cap: NativeUInt;
  out out_written: NativeUInt;
  out out_adler32: uint32): TLZHAMDecompStatus;

implementation

const
  LZHAM_DEFAULT_TABLE_UPDATE_RATE = 8;  // codec's internal default (index 7 -> {64,64})
                                        // *** verify against your lzham.h ***

  UINT_MAX = cUINT32_MAX;

type
  // All the adaptive models the decompressor owns.
  TDecompModels = record
    lit_table:      Tquasi_adaptive_huffman_data_model;
    delta_lit_table:Tquasi_adaptive_huffman_data_model;
    main_table:     Tquasi_adaptive_huffman_data_model;
    rep_len_table:  array[0..1] of Tquasi_adaptive_huffman_data_model;
    large_len_table:array[0..1] of Tquasi_adaptive_huffman_data_model;
    dist_lsb_table: Tquasi_adaptive_huffman_data_model;

    is_match_model: array[0..cNumStates-1] of Tadaptive_bit_model;
    is_rep_model:   array[0..cNumStates-1] of Tadaptive_bit_model;
    is_rep0_model:  array[0..cNumStates-1] of Tadaptive_bit_model;
    is_rep0_single_byte_model: array[0..cNumStates-1] of Tadaptive_bit_model;
    is_rep1_model:  array[0..cNumStates-1] of Tadaptive_bit_model;
    is_rep2_model:  array[0..cNumStates-1] of Tadaptive_bit_model;
  end;

// need-bytes callback: whole stream is already present, so just report EOF and
// hand back an empty buffer. The codec only calls this if it runs dry, which
// for a complete in-memory stream means the very end.
procedure DecompNeedBytes(num_bytes_consumed: NativeUInt; pPrivate: Pointer;
  var pBuf: puint8; var buf_size: NativeUInt; var eof_flag: Boolean);
begin
  // No more input; codec treats subsequent reads as zero bytes.
  eof_flag := True;
  // Leave pBuf/buf_size as-is; the codec guards reads by pDecode_buf_next<end.
end;

procedure ResetArithTables(var m: TDecompModels);
var i: Integer;
begin
  for i := 0 to cNumStates - 1 do
  begin
    m.is_match_model[i].clear;
    m.is_rep_model[i].clear;
    m.is_rep0_model[i].clear;
    m.is_rep0_single_byte_model[i].clear;
    m.is_rep1_model[i].clear;
    m.is_rep2_model[i].clear;
  end;
end;

// Frees every heap allocation owned by the decompressor's models. The Huffman
// tables allocate via raw GetMem/New (see Tquasi_adaptive_huffman_data_model.clear)
// so they are NOT auto-finalized - without this call they leak on every decode.
// The bit-models are plain uint16 and own no heap.
procedure ClearModels(var m: TDecompModels);
begin
  m.lit_table.clear;
  m.delta_lit_table.clear;
  m.main_table.clear;
  m.rep_len_table[0].clear;
  m.rep_len_table[1].clear;
  m.large_len_table[0].clear;
  m.large_len_table[1].clear;
  m.dist_lsb_table.clear;
end;

procedure ResetHuffTables(var m: TDecompModels);
begin
  m.lit_table.reset;
  m.delta_lit_table.reset;
  m.main_table.reset;
  m.rep_len_table[0].reset;
  m.rep_len_table[1].reset;
  m.large_len_table[0].reset;
  m.large_len_table[1].reset;
  m.dist_lsb_table.reset;
end;

procedure ResetAllTables(var m: TDecompModels);
begin
  ResetHuffTables(m);
  ResetArithTables(m);
end;

procedure ResetHuffTableUpdateRates(var m: TDecompModels);
begin
  m.lit_table.reset_update_rate;
  m.delta_lit_table.reset_update_rate;
  m.main_table.reset_update_rate;
  m.rep_len_table[0].reset_update_rate;
  m.rep_len_table[1].reset_update_rate;
  m.large_len_table[0].reset_update_rate;
  m.large_len_table[1].reset_update_rate;
  m.dist_lsb_table.reset_update_rate;
end;

// Copy an initialized model into another (equivalent to model.assign(src) for
// decode-side models: re-init with the same parameters yields identical state).
function AssignModel(var dst: Tquasi_adaptive_huffman_data_model;
  const src: Tquasi_adaptive_huffman_data_model): Boolean;
begin
  Result := dst.init2(False, src.m_total_syms, src.m_max_update_interval,
    src.m_adapt_rate, nil);
end;

function ClampU(v, lo, hi: uint): uint; inline;
begin
  if v < lo then Result := lo
  else if v > hi then Result := hi
  else Result := v;
end;

function LZHAM_DecompressMemory(const params: TLZHAMDecompParams;
  pIn: puint8; in_size: NativeUInt;
  pOut: puint8; out_cap: NativeUInt;
  out out_written: NativeUInt;
  out out_adler32: uint32): TLZHAMDecompStatus;
var
  codec: Tsymbol_codec;
  m: TDecompModels;
  base: TLZDecompBase;

  dict_size, dict_size_mask: uint;
  out_buf_size: NativeUInt;
  pDst: puint8;
  dst_ofs: uint;

  max_update_interval, update_interval_slow_rate, rate: uint;
  succeeded: Boolean;
  status: TLZHAMDecompStatus;
  finished: Boolean;

  block_type, flush_tmp, n, nn: uint;
  block_flush_type: uint;

  match_hist0, match_hist1, match_hist2, match_hist3: int32;
  cur_state: uint;
  match_model_index, is_match_bit: uint;

  // literal
  match_hist0_ofs, rep_lit0, r: uint;
  // match
  match_len: uint;
  is_rep, is_rep0, is_rep0_len1, is_rep1, is_rep2: uint;
  sym, match_slot, num_extra_bits, extra_bits, e, j, hk, hb: uint;
  temp: int32;
  src_ofs: uint;
  pCopy_src, pCopy_dst: puint8;
  i: Integer;
  c: uint8;

  // raw block
  num_raw_bytes_remaining, num_raw_bytes_check_bits: uint;
  rb0, rb1, rb2: uint;
  bbyte: int32;

  file_adler32, lo16: uint;
  computed_adler32: uint32;

  label block_loop, comp_inner_done, done;
begin
  out_written := 0;
  out_adler32 := 0;
  FillChar(m, SizeOf(m), 0);
  codec.reset;

  try

  LZ_InitPositionSlots(base, params.m_dict_size_log2);
  dict_size := uint32(1) shl params.m_dict_size_log2;
  dict_size_mask := UINT_MAX;     // unbuffered
  out_buf_size := out_cap;

  pDst := pOut;
  dst_ofs := 0;

  // Derive table update rates (matches the reference block at lines 427-436).
  max_update_interval := params.m_table_max_update_interval;
  update_interval_slow_rate := params.m_table_update_interval_slow_rate;
  if (max_update_interval = 0) and (update_interval_slow_rate = 0) then
  begin
    rate := params.m_table_update_rate;
    if rate = 0 then rate := LZHAM_DEFAULT_TABLE_UPDATE_RATE;
    rate := ClampU(rate, 1, LZHAM_FASTEST_TABLE_UPDATE_RATE) - 1;
    max_update_interval := g_table_update_settings[rate].m_max_update_interval;
    update_interval_slow_rate := g_table_update_settings[rate].m_slow_rate;
  end;

  if not codec.start_decoding(pIn, in_size, True, @DecompNeedBytes, nil) then
  begin
    Result := LZHAM_DEC_FAILED_INITIALIZING; Exit;
  end;

  // Initialize models (matches lines 438-449).
  succeeded := m.lit_table.init2(False, 256, max_update_interval, update_interval_slow_rate, nil);
  succeeded := succeeded and AssignModel(m.delta_lit_table, m.lit_table);

  succeeded := succeeded and m.main_table.init2(False,
    cLZXNumSpecialLengths + (base.m_num_lzx_slots - cLZXLowestUsableMatchSlot) * 8,
    max_update_interval, update_interval_slow_rate, nil);

  succeeded := succeeded and m.rep_len_table[0].init2(False,
    cNumHugeMatchCodes + (cMaxMatchLen - cMinMatchLen + 1),
    max_update_interval, update_interval_slow_rate, nil);
  succeeded := succeeded and AssignModel(m.rep_len_table[1], m.rep_len_table[0]);

  succeeded := succeeded and m.large_len_table[0].init2(False,
    cNumHugeMatchCodes + cLZXNumSecondaryLengths,
    max_update_interval, update_interval_slow_rate, nil);
  succeeded := succeeded and AssignModel(m.large_len_table[1], m.large_len_table[0]);

  succeeded := succeeded and m.dist_lsb_table.init2(False, 16,
    max_update_interval, update_interval_slow_rate, nil);

  if not succeeded then begin Result := LZHAM_DEC_FAILED_INITIALIZING; Exit; end;

  // The C++ adaptive_bit_model has a constructor that calls clear()
  // (m_bit_0_prob := 1024). Here they are plain records inside TDecompModels,
  // which FillChar has just zeroed, so m_bit_0_prob = 0. decode_arith_bit
  // then computes x := 0 * (m_arith_length shr 11) = 0 and
  // bit := Ord(m_arith_value >= 0), which is ALWAYS 1 - and neither
  // m_arith_value nor m_arith_length ever changes. Every arithmetic bit
  // decodes as 1 and the decoder produces garbage from the first symbol.
  ResetArithTables(m);

  status := LZHAM_DEC_SUCCESS;
  finished := False;

  // ---- Output block loop --------------------------------------------------
block_loop:
  repeat
    block_type := codec.get_bits(cBlockHeaderBits);

    if block_type = cSyncBlock then
    begin
      flush_tmp := codec.get_bits(cBlockFlushTypeBits);
      if flush_tmp = 1 then ResetHuffTableUpdateRates(m)
      else if flush_tmp = 2 then ResetAllTables(m);

      codec.decode_align_to_byte;

      n := codec.get_bits(16);
      if n <> 0 then begin Result := LZHAM_DEC_FAILED_BAD_SYNC_BLOCK; Exit; end;
      n := codec.get_bits(16);
      if n <> $FFFF then begin Result := LZHAM_DEC_FAILED_BAD_SYNC_BLOCK; Exit; end;
      // (sync/full flush caller hand-off is a no-op in whole-buffer mode)
    end

    else if block_type = cRawBlock then
    begin
      num_raw_bytes_remaining := codec.get_bits(24);
      num_raw_bytes_check_bits := codec.get_bits(8);
      rb0 := num_raw_bytes_remaining and $FF;
      rb1 := (num_raw_bytes_remaining shr 8) and $FF;
      rb2 := (num_raw_bytes_remaining shr 16) and $FF;
      if num_raw_bytes_check_bits <> ((rb0 xor rb1) xor rb2) then
      begin
        Result := LZHAM_DEC_FAILED_BAD_RAW_BLOCK; Exit;
      end;
      Inc(num_raw_bytes_remaining);

      codec.decode_align_to_byte;

      // Flush full bytes still sitting in the bit buffer.
      while num_raw_bytes_remaining <> 0 do
      begin
        bbyte := codec.decode_remove_byte_from_bit_buf;
        if bbyte < 0 then Break;
        if dst_ofs >= out_buf_size then
        begin
          Result := LZHAM_DEC_FAILED_DEST_BUF_TOO_SMALL; Exit;
        end;
        pDst[dst_ofs] := uint8(bbyte);
        Inc(dst_ofs);
        Dec(num_raw_bytes_remaining);
      end;

      // Bulk-copy the remainder directly from the input buffer.
      while num_raw_bytes_remaining <> 0 do
      begin
        // In whole-buffer mode all input is present; consume from where the
        // codec left off.
        n := uint(codec.m_pDecode_buf_end - codec.m_pDecode_buf_next);
        if n = 0 then begin Result := LZHAM_DEC_FAILED_EXPECTED_MORE_RAW_BYTES; Exit; end;
        if n > num_raw_bytes_remaining then n := num_raw_bytes_remaining;
        if (dst_ofs + n) > out_buf_size then
        begin
          Result := LZHAM_DEC_FAILED_DEST_BUF_TOO_SMALL; Exit;
        end;
        Move(codec.m_pDecode_buf_next^, pDst[dst_ofs], n);
        Inc(codec.m_pDecode_buf_next, n);
        Inc(dst_ofs, n);
        Dec(num_raw_bytes_remaining, n);
      end;
    end

    else if block_type = cCompBlock then
    begin
      codec.start_arith_decoding;

      match_hist0 := 1; match_hist1 := 1; match_hist2 := 1; match_hist3 := 1;
      cur_state := 0;

      block_flush_type := codec.get_bits(cBlockFlushTypeBits);
      if block_flush_type = 1 then ResetHuffTableUpdateRates(m)
      else if block_flush_type = 2 then ResetAllTables(m);

      while True do
      begin
        match_model_index := cur_state;
        is_match_bit := codec.decode_arith_bit(m.is_match_model[match_model_index]);

        if is_match_bit = 0 then
        begin
          // ---- literal ----
          if dst_ofs >= out_buf_size then
          begin
            Result := LZHAM_DEC_FAILED_DEST_BUF_TOO_SMALL; Exit;
          end;

          if cur_state < cNumLitStates then
          begin
            r := codec.decode_huff(m.lit_table);
            pDst[dst_ofs] := uint8(r);
          end
          else
          begin
            match_hist0_ofs := uint(int32(dst_ofs) - match_hist0);
            rep_lit0 := pDst[match_hist0_ofs and dict_size_mask];
            r := codec.decode_huff(m.delta_lit_table);
            r := r xor rep_lit0;
            pDst[dst_ofs] := uint8(r);
          end;

          cur_state := s_literal_next_state[cur_state];
          Inc(dst_ofs);
        end
        else
        begin
          // ---- match ----
          match_len := 1;

          is_rep := codec.decode_arith_bit(m.is_rep_model[cur_state]);
          if is_rep <> 0 then
          begin
            is_rep0 := codec.decode_arith_bit(m.is_rep0_model[cur_state]);
            if is_rep0 <> 0 then
            begin
              is_rep0_len1 := codec.decode_arith_bit(m.is_rep0_single_byte_model[cur_state]);
              if is_rep0_len1 <> 0 then
              begin
                if cur_state < cNumLitStates then cur_state := 9 else cur_state := 11;
                // match_len stays 1
              end
              else
              begin
                match_len := codec.decode_huff(m.rep_len_table[Ord(cur_state >= cNumLitStates)]);
                Inc(match_len, cMinMatchLen);
                if match_len = (cMaxMatchLen + 1) then
                begin
                  match_len := 0;
                  repeat
                    hb := codec.get_bits(1);
                    if hb = 0 then Break;
                    Inc(match_len);
                  until match_len >= 3;
                  hk := codec.get_bits(s_huge_match_code_len[match_len]);
                  match_len := s_huge_match_base_len[match_len] + hk;
                end;
                if cur_state < cNumLitStates then cur_state := 8 else cur_state := 11;
              end;
            end
            else
            begin
              match_len := codec.decode_huff(m.rep_len_table[Ord(cur_state >= cNumLitStates)]);
              Inc(match_len, cMinMatchLen);
              if match_len = (cMaxMatchLen + 1) then
              begin
                match_len := 0;
                repeat
                  hb := codec.get_bits(1);
                  if hb = 0 then Break;
                  Inc(match_len);
                until match_len >= 3;
                hk := codec.get_bits(s_huge_match_code_len[match_len]);
                match_len := s_huge_match_base_len[match_len] + hk;
              end;

              is_rep1 := codec.decode_arith_bit(m.is_rep1_model[cur_state]);
              if is_rep1 <> 0 then
              begin
                temp := match_hist1;
                match_hist1 := match_hist0;
                match_hist0 := temp;
              end
              else
              begin
                is_rep2 := codec.decode_arith_bit(m.is_rep2_model[cur_state]);
                if is_rep2 <> 0 then
                begin
                  temp := match_hist2;
                  match_hist2 := match_hist1;
                  match_hist1 := match_hist0;
                  match_hist0 := temp;
                end
                else
                begin
                  temp := match_hist3;
                  match_hist3 := match_hist2;
                  match_hist2 := match_hist1;
                  match_hist1 := match_hist0;
                  match_hist0 := temp;
                end;
              end;
              if cur_state < cNumLitStates then cur_state := 8 else cur_state := 11;
            end;
          end
          else
          begin
            // ---- normal/full match ----
            sym := codec.decode_huff(m.main_table);
            sym := uint(int32(sym) - int32(cLZXNumSpecialLengths));

            if int32(sym) < 0 then
            begin
              if int32(sym) = (cLZXSpecialCodeEndOfBlockCode - int32(cLZXNumSpecialLengths)) then
                Break  // end of block
              else
              begin
                // partial state reset
                match_hist0 := 1; match_hist1 := 1; match_hist2 := 1; match_hist3 := 1;
                cur_state := 0;
                Continue;
              end;
            end;

            match_len := (sym and 7) + 2;
            match_slot := (sym shr 3) + cLZXLowestUsableMatchSlot;

            if match_len = 9 then
            begin
              e := codec.decode_huff(m.large_len_table[Ord(cur_state >= cNumLitStates)]);
              Inc(match_len, e);
              if match_len = (cMaxMatchLen + 1) then
              begin
                match_len := 0;
                repeat
                  hb := codec.get_bits(1);
                  if hb = 0 then Break;
                  Inc(match_len);
                until match_len >= 3;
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
              j := codec.decode_huff(m.dist_lsb_table);
              Inc(extra_bits, j);
            end;

            match_hist3 := match_hist2;
            match_hist2 := match_hist1;
            match_hist1 := match_hist0;
            match_hist0 := int32(g_lzx_position_base[match_slot] + extra_bits);

            if cur_state < cNumLitStates then cur_state := cNumLitStates
            else cur_state := cNumLitStates + 3;
          end;

          // ---- copy match ----
          if (uint(match_hist0) > dst_ofs) or ((dst_ofs + match_len) > out_buf_size) then
          begin
            Result := LZHAM_DEC_FAILED_BAD_CODE; Exit;
          end;

          src_ofs := (dst_ofs - uint(match_hist0)) and dict_size_mask;
          pCopy_src := pDst + src_ofs;
          pCopy_dst := pDst + dst_ofs;

          if match_hist0 = 1 then
          begin
            c := pCopy_src^;
            if match_len < 8 then
            begin
              for i := match_len downto 1 do
              begin pCopy_dst^ := c; Inc(pCopy_dst); end;
            end
            else
              FillChar(pCopy_dst^, match_len, c);
          end
          else
          begin
            if (match_len < 8) or (int32(match_len) > match_hist0) then
            begin
              for i := match_len downto 1 do
              begin pCopy_dst^ := pCopy_src^; Inc(pCopy_dst); Inc(pCopy_src); end;
            end
            else
              Move(pCopy_src^, pCopy_dst^, match_len);
          end;
          Inc(dst_ofs, match_len);
        end;
      end; // comp inner for(;;)

      codec.decode_align_to_byte;
    end

    else if block_type = cEOFBlock then
    begin
      status := LZHAM_DEC_SUCCESS;
      finished := True;
    end

    else
    begin
      status := LZHAM_DEC_FAILED_BAD_CODE;
      finished := True;
    end;

  until finished or (status <> LZHAM_DEC_SUCCESS);

  if status = LZHAM_DEC_SUCCESS then
  begin
    codec.decode_align_to_byte;
    file_adler32 := codec.get_bits(16);
    lo16 := codec.get_bits(16);
    file_adler32 := (file_adler32 shl 16) or lo16;

    out_adler32 := file_adler32;

    if params.m_compute_adler32 then
    begin
      computed_adler32 := LZHAM_adler32(pDst, dst_ofs, cInitAdler32);
      if file_adler32 <> computed_adler32 then
        status := LZHAM_DEC_FAILED_ADLER32
      else
        out_adler32 := computed_adler32;
    end;
  end;

  codec.stop_decoding;
  out_written := dst_ofs;
  Result := status;

  finally
    ClearModels(m);   // free raw-allocated Huffman tables (every exit path)
    codec.reset;      // release codec's own output/decode buffers
  end;
end;

end.
