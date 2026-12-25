unit LZHAM_Types;
{
  LZHAM_Types.pas

  Foundation unit for the native Delphi/FPC port of LZHAM.
  Ported from (reference C++):
    - lzham_types.h            (integer type aliases)
    - lzham_lzdecompbase.h     (CLZDecompBase constants)
    - lzham_lzdecompbase.cpp   (position-slot tables, table_update_settings,
                                g_num_lzx_position_slots)
    - lzham_lzdecomp.cpp       (s_literal_next_state, huge-match tables)
    - lzham_symbol_codec.h     (arith coder constants)

  Target: FPC 3.2.2. Byte-exact fidelity to the x64 reference build is the goal.
  Range/overflow checks MUST be off in the hot codec units; this unit only
  declares data, but we set the switches locally for safety of the initialized
  arrays (large hex literals with the high bit set).
}

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}
{$Q-}  // no overflow checking
{$R-}  // no range checking

interface

type
  // --- Integer type aliases (lzham_types.h) ---------------------------------
  // Widths chosen to match the C++ reference exactly.
  int8    = ShortInt;
  uint8   = Byte;
  int16   = SmallInt;
  uint16  = Word;
  int32   = LongInt;
  uint32  = LongWord;
  int64_t = Int64;

  // 'uint' in the reference is a 32-bit unsigned int on all targeted platforms.
  uint    = LongWord;

  puint8  = ^uint8;
  puint16 = ^uint16;
  puint32 = ^uint32;

const
  cUINT16_MAX = uint16($FFFF);
  cUINT32_MAX = uint32($FFFFFFFF);
  cUINT64_MAX = uint64($FFFFFFFFFFFFFFFF);

// ---------------------------------------------------------------------------
// CLZDecompBase format constants (lzham_lzdecompbase.h)
// ---------------------------------------------------------------------------
const
  cMinMatchLen        = 2;
  cMaxMatchLen        = 257;

  cMaxHugeMatchLen    = 65536;

  cMinDictSizeLog2    = 15;
  cMaxDictSizeLog2    = 29;

  cMatchHistSize      = 4;
  cMaxLen2MatchDist   = 2047;

  cLZXNumSecondaryLengths = 249;

  cNumHugeMatchCodes      = 1;
  cMaxHugeMatchCodeBits   = 16;

  cLZXNumSpecialLengths   = 2;

  cLZXLowestUsableMatchSlot = 1;
  cLZXMaxPositionSlots      = 128;

  // special-length codes
  cLZXSpecialCodeEndOfBlockCode     = 0;
  cLZXSpecialCodePartialStateReset  = 1;

  // debug sync marker (only used if LZHAM_LZDEBUG builds; kept for reference)
  cLZHAMDebugSyncMarkerValue = 666;
  cLZHAMDebugSyncMarkerBits  = 12;

  // block header layout
  cBlockHeaderBits    = 2;
  cBlockCheckBits     = 4;
  cBlockFlushTypeBits = 2;

  // block header types
  cSyncBlock = 0;
  cCompBlock = 1;
  cRawBlock  = 2;
  cEOFBlock  = 3;

  // LZ state machine
  cNumStates    = 12;
  cNumLitStates = 7;

// ---------------------------------------------------------------------------
// Dict-size log2 bounds mirrored from include/lzham.h
// (LZHAM_MIN_DICT_SIZE_LOG2 / _MAX_DICT_SIZE_LOG2_X64). Keep in sync with the
// reference build you test against.
// ---------------------------------------------------------------------------
const
  LZHAM_MIN_DICT_SIZE_LOG2     = 15;
  LZHAM_MAX_DICT_SIZE_LOG2_X86 = 26;
  LZHAM_MAX_DICT_SIZE_LOG2_X64 = 29;

// ---------------------------------------------------------------------------
// Arithmetic-coder constants (lzham_symbol_codec.h)
// ---------------------------------------------------------------------------
const
  cSymbolCodecArithMinLen        = uint32($01000000);
  cSymbolCodecArithMaxLen        = uint32($FFFFFFFF);

  cSymbolCodecArithProbBits      = 11;
  cSymbolCodecArithProbScale     = 1 shl cSymbolCodecArithProbBits;       // 2048
  cSymbolCodecArithProbHalfScale = 1 shl (cSymbolCodecArithProbBits - 1); // 1024
  cSymbolCodecArithProbMoveBits  = 5;

  // bit-cost scaling
  cBitCostScaleShift = 24;
  cBitCostScale      = uint32(1) shl cBitCostScaleShift;

type
  bit_cost_t = uint64;

const
  cBitCostMax = cUINT64_MAX;

// ---------------------------------------------------------------------------
// Static LZX position-slot tables (lzham_lzdecompbase.cpp).
// These are the compile-time-initialized arrays; init_position_slots() only
// selects m_num_lzx_slots from these. Copied VERBATIM from the reference.
// ---------------------------------------------------------------------------
const
  g_lzx_position_base: array[0..cLZXMaxPositionSlots-1] of uint32 = (
    $0, $1, $2, $3, $4, $6, $8, $C, $10, $18, $20, $30, $40, $60, $80, $C0,
    $100, $180, $200, $300, $400, $600, $800, $C00, $1000, $1800, $2000, $3000, $4000, $6000, $8000, $C000,
    $10000, $18000, $20000, $30000, $40000, $60000, $80000, $C0000, $100000, $180000, $200000, $300000, $400000, $600000, $800000, $C00000,
    $1000000, $1800000, $2000000, $3000000, $4000000, $6000000, $8000000, $A000000, $C000000, $E000000, $10000000, $12000000, $14000000, $16000000, $18000000, $1A000000,
    $1C000000, $1E000000, $20000000, $22000000, $24000000, $26000000, $28000000, $2A000000, $2C000000, $2E000000, $30000000, $32000000, $34000000, $36000000, $38000000, $3A000000,
    $3C000000, $3E000000, $40000000, $42000000, $44000000, $46000000, $48000000, $4A000000, $4C000000, $4E000000, $50000000, $52000000, $54000000, $56000000, $58000000, $5A000000,
    $5C000000, $5E000000, $60000000, $62000000, $64000000, $66000000, $68000000, $6A000000, $6C000000, $6E000000, $70000000, $72000000, $74000000, $76000000, $78000000, $7A000000,
    $7C000000, $7E000000, uint32($80000000), uint32($82000000), uint32($84000000), uint32($86000000), uint32($88000000), uint32($8A000000), uint32($8C000000), uint32($8E000000), uint32($90000000), uint32($92000000), uint32($94000000), uint32($96000000), uint32($98000000), uint32($9A000000)
  );

  g_lzx_position_extra_mask: array[0..cLZXMaxPositionSlots-1] of uint32 = (
    $0, $0, $0, $0, $1, $1, $3, $3, $7, $7, $F, $F, $1F, $1F, $3F, $3F,
    $7F, $7F, $FF, $FF, $1FF, $1FF, $3FF, $3FF, $7FF, $7FF, $FFF, $FFF, $1FFF, $1FFF, $3FFF, $3FFF,
    $7FFF, $7FFF, $FFFF, $FFFF, $1FFFF, $1FFFF, $3FFFF, $3FFFF, $7FFFF, $7FFFF, $FFFFF, $FFFFF, $1FFFFF, $1FFFFF, $3FFFFF, $3FFFFF,
    $7FFFFF, $7FFFFF, $FFFFFF, $FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF,
    $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF,
    $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF,
    $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF,
    $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF, $1FFFFFF
  );

  g_lzx_position_extra_bits: array[0..cLZXMaxPositionSlots-1] of uint8 = (
    $0, $0, $0, $0, $1, $1, $2, $2, $3, $3, $4, $4, $5, $5, $6, $6,
    $7, $7, $8, $8, $9, $9, $A, $A, $B, $B, $C, $C, $D, $D, $E, $E,
    $F, $F, $10, $10, $11, $11, $12, $12, $13, $13, $14, $14, $15, $15, $16, $16,
    $17, $17, $18, $18, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19,
    $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19,
    $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19,
    $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19,
    $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19
  );

  // g_num_lzx_position_slots[dict_size_log2 - LZHAM_MIN_DICT_SIZE_LOG2]
  g_num_lzx_position_slots: array[0..14] of uint8 = (
    30, 32, 34, 36, 38, 40, 42, 44, 46, 48, 50, 52, 54, 58, 66
  );

// ---------------------------------------------------------------------------
// table_update_settings g_table_update_settings[] (lzham_lzdecompbase.cpp).
// Index by adapt-rate selector; array length == LZHAM_FASTEST_TABLE_UPDATE_RATE.
// ---------------------------------------------------------------------------
type
  table_update_settings = record
    m_max_update_interval: uint16;
    m_slow_rate: uint16;
  end;

const
  g_table_update_settings: array[0..19] of table_update_settings = (
    (m_max_update_interval: 4;    m_slow_rate: 32),   // crazy slow!
    (m_max_update_interval: 5;    m_slow_rate: 33),
    (m_max_update_interval: 6;    m_slow_rate: 34),
    (m_max_update_interval: 7;    m_slow_rate: 35),
    (m_max_update_interval: 8;    m_slow_rate: 36),

    (m_max_update_interval: 16;   m_slow_rate: 48),
    (m_max_update_interval: 32;   m_slow_rate: 72),
    (m_max_update_interval: 64;   m_slow_rate: 64),   // codec's internal default
    (m_max_update_interval: 98;   m_slow_rate: 80),
    (m_max_update_interval: 128;  m_slow_rate: 96),

    (m_max_update_interval: 192;  m_slow_rate: 112),
    (m_max_update_interval: 256;  m_slow_rate: 128),
    (m_max_update_interval: 512;  m_slow_rate: 128 + 16*2),
    (m_max_update_interval: 1024; m_slow_rate: 128 + 16*4),
    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*6),

    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*8),
    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*10),
    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*12),
    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*14),
    (m_max_update_interval: 2048; m_slow_rate: 128 + 16*16)
  );

  // count of entries == LZHAM_FASTEST_TABLE_UPDATE_RATE
  LZHAM_FASTEST_TABLE_UPDATE_RATE = 20;

// ---------------------------------------------------------------------------
// LZ decode helper tables (lzham_lzdecomp.cpp)
// ---------------------------------------------------------------------------
const
  // s_literal_next_state[24]
  s_literal_next_state: array[0..23] of uint8 = (
    0, 0, 0, 0, 1, 2, 3,          // 0-6: literal states
    4, 5, 6, 4, 5,                // 7-11: match states
    7, 7, 7, 7, 7, 7, 7, 10, 10, 10, 10, 10  // 12-23: unused
  );

  // Huge-match decode tables. Note: base values depend on cMaxMatchLen.
  s_huge_match_base_len: array[0..3] of uint = (
    cMaxMatchLen + 1,
    cMaxMatchLen + 1 + 256,
    cMaxMatchLen + 1 + 256 + 1024,
    cMaxMatchLen + 1 + 256 + 1024 + 4096
  );

  s_huge_match_code_len: array[0..3] of uint8 = ( 8, 10, 12, 16 );

// ---------------------------------------------------------------------------
// Runtime position-slot selection (init_position_slots).
// The base/mask/extra_bits arrays above are constant across dict sizes; only
// the slot COUNT varies. This mirrors CLZDecompBase::init_position_slots.
// ---------------------------------------------------------------------------
type
  TLZDecompBase = record
    m_dict_size_log2: uint;
    m_dict_size:      uint;
    m_num_lzx_slots:  uint;
  end;

procedure LZ_InitPositionSlots(var base: TLZDecompBase; dict_size_log2: uint);

implementation

procedure LZ_InitPositionSlots(var base: TLZDecompBase; dict_size_log2: uint);
begin
  // LZHAM_ASSERT(dict_size_log2 in [MIN..MAX_X64]) in the reference.
  base.m_dict_size_log2 := dict_size_log2;
  base.m_dict_size      := uint32(1) shl dict_size_log2;
  base.m_num_lzx_slots  :=
    g_num_lzx_position_slots[dict_size_log2 - LZHAM_MIN_DICT_SIZE_LOG2];
end;

end.
