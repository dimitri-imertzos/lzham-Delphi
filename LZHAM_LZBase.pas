unit LZHAM_LZBase;
{
  LZHAM_LZBase.pas

  Ported from lzham_lzbase.h / .cpp.

  CLZBase adds the fast position-slot lookup tables (m_slot_tab0/1/2) on top of
  the CLZDecompBase position data in LZHAM_Types. The reference ships these
  tables as static literals; here they are BUILT AT RUNTIME using the exact
  generation logic from init_slot_tabs() (the #if 0 block in the reference),
  which is deterministic and therefore byte-exact.

  compute_lzx_position_slot maps a match distance to (slot, offset) - the core
  of match distance coding, used by both the match accelerator's tie-breaking
  and the parser's cost model / emitter.

  Target: FPC 3.2.2.
}

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}
{$Q-}
{$R-}

interface

uses
  LZHAM_Types;

type
  TCLZBase = record
    base: TLZDecompBase;           // m_dict_size_log2 / m_dict_size / m_num_lzx_slots

    m_slot_tab0: array[0..4095] of uint8;
    m_slot_tab1: array[0..511] of uint8;
    m_slot_tab2: array[0..255] of uint8;

    procedure init(dict_size_log2: uint);
    procedure init_slot_tabs;
    procedure compute_lzx_position_slot(dist: uint; out slot, ofs: uint); inline;
  end;
  PCLZBase = ^TCLZBase;

implementation

procedure TCLZBase.init(dict_size_log2: uint);
begin
  LZ_InitPositionSlots(base, dict_size_log2);
  init_slot_tabs;
end;

procedure TCLZBase.init_slot_tabs;
var
  i, lo, hi, shift, n, idx: uint;
  which: Integer;   // 0/1/2 -> which slot_tab
begin
  FillChar(m_slot_tab0, SizeOf(m_slot_tab0), 0);
  FillChar(m_slot_tab1, SizeOf(m_slot_tab1), 0);
  FillChar(m_slot_tab2, SizeOf(m_slot_tab2), 0);

  for i := 0 to base.m_num_lzx_slots - 1 do
  begin
    lo := g_lzx_position_base[i];
    hi := lo + g_lzx_position_extra_mask[i];

    if hi < $1000 then begin which := 0; shift := 0;  n := 4096; end
    else if hi < $100000 then begin which := 1; shift := 11; n := 512; end
    else if hi < $1000000 then begin which := 2; shift := 16; n := 256; end
    else Break;

    lo := lo shr shift;
    hi := hi shr shift;
    // hi < n guaranteed by construction
    case which of
      0: for idx := lo to hi do m_slot_tab0[idx] := uint8(i);
      1: for idx := lo to hi do m_slot_tab1[idx] := uint8(i);
      2: for idx := lo to hi do m_slot_tab2[idx] := uint8(i);
    end;
  end;
end;

procedure TCLZBase.compute_lzx_position_slot(dist: uint; out slot, ofs: uint);
var
  s: uint;
begin
  if dist < $1000 then
    s := m_slot_tab0[dist]
  else if dist < $100000 then
    s := m_slot_tab1[dist shr 11]
  else if dist < $1000000 then
    s := m_slot_tab2[dist shr 16]
  else if dist < $2000000 then
    s := 48 + ((dist - $1000000) shr 23)
  else if dist < $4000000 then
    s := 50 + ((dist - $2000000) shr 24)
  else
    s := 52 + ((dist - $4000000) shr 25);

  ofs := (dist - g_lzx_position_base[s]) and g_lzx_position_extra_mask[s];
  slot := s;
end;

end.
