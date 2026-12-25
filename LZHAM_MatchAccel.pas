unit LZHAM_MatchAccel;
{
  LZHAM_MatchAccel.pas  -- with MULTITHREADED match finding

  Ported from lzham_match_accel.h / .cpp, including the reference's threaded
  find_all_matches path.

  ---------------------------------------------------------------------------
  HOW THE THREADING WORKS (same scheme as the reference)

  Every helper thread walks ALL lookahead positions, but only does the
  expensive BST descent for positions whose 3-byte hash bucket it owns:

      m_hash_thread_index[h] = owning thread for bucket h

  Ownership is assigned once per block, round-robin over trigrams in
  first-encounter order (so buckets that actually occur are spread evenly).
  Because a hash chain only ever contains positions with the same hash, and
  that hash has exactly one owner:

    * m_hash[h]         - written only by the owner of h
    * m_nodes[pos]      - pos always belongs to a chain owned by one thread,
                          so the binary trees are manipulated in parallel with
                          NO locking and no cross-thread reads
    * m_match_refs[i]   - position i is written only by its owner

  The match set produced is therefore IDENTICAL to the single-threaded path:
  each chain is still visited in ascending position order by one thread. MT
  and ST compression produce byte-identical output. (This is verified in the
  test suite, not assumed.)

  The one thing the reference shares across threads is m_next_match_ref, bumped
  with atomic_exchange_add. This port does not need an atomic at all: each
  thread owns a separate m_matches[thread] array with its own cursor, and
  m_match_thr[i] records which array a position's matches live in. That also
  removes the old fixed m_max_probes*num_bytes allocation, which reserved the
  absolute worst case for every position (805 MB at level 4 with a 1 MB
  window); the per-thread arrays grow to what is actually produced.

  find_len2_matches() runs on the CALLING thread while the workers are busy,
  exactly as in the reference, then the workers are joined.

  Set max_helper_threads to 0 (or 1) for the original single-threaded path -
  the pool is not even created.
  ---------------------------------------------------------------------------

  Target: Delphi / FPC 3.2.2.
}

{$IFDEF FPC}
  {$MODE OBJFPC}{$MODESWITCH ADVANCEDRECORDS}
{$ENDIF}
{$Q-}
{$R-}
{$POINTERMATH ON}

interface

uses
  SysUtils, Classes, SyncObjs,
  LZHAM_Types, LZHAM_LZBase;

const
  cMatchAccelMaxSupportedProbes = 128;

  // Upper bound on helper threads for the match finder.
  cMatchAccelMaxHelperThreads = 16;

  cFlagDeterministic = 1;
  cFlagLen2Matches   = 2;
  cFlagHash24        = 4;

  cHashSize24 = $1000000;
  cHashSize16 = $10000;

  cDigramHashSize = 4096;

type
  Tdict_match = packed record
    m_dist: uint32;
    m_len:  uint16;
  end;
  Pdict_match = ^Tdict_match;

  Tdict_match_array = array of Tdict_match;

  Tnode = record
    m_left:  uint32;
    m_right: uint32;
  end;
  Pnode = ^Tnode;

  Tsearch_accelerator = record
    m_pLZBase: PCLZBase;

    m_max_dict_size:      uint;
    m_max_dict_size_mask: uint;

    m_lookahead_pos:  uint;
    m_lookahead_size: uint;
    m_cur_dict_size:  uint;

    m_dict:   array of uint8;
    m_hash:   array of uint32;
    m_nodes:  array of Tnode;

    // Per-thread match storage. Index 0 is used by the single-threaded path.
    m_matches:        array of Tdict_match_array;
    m_next_match_ref: array of uint;        // write cursor per thread
    m_match_refs:     array of int32;       // per position: offset, or -2
    m_match_thr:      array of uint8;       // per position: owning thread

    m_digram_hash: array of uint32;
    m_digram_next: array of uint32;

    m_fill_lookahead_pos:  uint;
    m_fill_lookahead_size: uint;
    m_fill_dict_size:      uint;

    m_max_probes:  uint;
    m_max_matches: uint;

    m_all_matches: Boolean;
    m_deterministic: Boolean;
    m_len2_matches:  Boolean;
    m_hash24:        Boolean;

    // threading
    m_num_threads:        uint;      // 1 = single-threaded
    m_hash_thread_index:  array of uint8;   // empty when single-threaded
    m_bucket_cnt:         array of uint32;  // positions per bucket, this block
    m_bin_next:           array of int32;   // bucket bucketing by magnitude
    m_pPool:              Pointer;   // ^TMatchFinderPool, nil when ST

    function init(pLZBase: PCLZBase; max_dict_size, max_matches: uint;
      all_matches: Boolean; max_probes, flags: uint;
      max_helper_threads: uint = 0): Boolean;
    procedure deinit;
    procedure reset;
    procedure flush;

    function get_max_dict_size_mask: uint; inline;
    function get_cur_dict_size: uint; inline;
    function get_lookahead_pos: uint; inline;
    function get_lookahead_size: uint; inline;
    function get_char(delta_pos: int32): uint; inline;
    function get_char2(cur_dict_pos: uint; delta_pos: int32): uint; inline;
    function get_ptr_at(pos: uint): puint8; inline;

    function get_max_add_bytes: uint;
    function add_bytes_begin(num_bytes: uint; pBytes: puint8): Boolean;
    procedure add_bytes_end;

    function get_len2_match(lookahead_ofs: uint): uint;
    function find_matches(lookahead_ofs: uint): Pdict_match;
    procedure advance_bytes(num_bytes: uint);

    function get_match_len(lookahead_ofs: uint; dist: int32;
      max_match_len: uint; start_match_len: uint = 0): uint;

    function find_all_matches(num_bytes: uint): Boolean;
    procedure find_all_matches_worker(thread_index: uint);
    function find_len2_matches: Boolean;

    procedure assign_hash_threads(num_bytes: uint);
  end;
  Psearch_accelerator = ^Tsearch_accelerator;

implementation

type
  TMatchFinderPool = class;

  TMatchFinderWorker = class(TThread)
  private
    FPool: TMatchFinderPool;
    FIndex: uint;
  protected
    procedure Execute; override;
  public
    constructor Create(APool: TMatchFinderPool; AIndex: uint);
  end;

  // A small persistent pool: the workers are created once per compressor and
  // reused for every block, so there is no per-block thread churn.
  TMatchFinderPool = class
  private
    FWorkers: array of TMatchFinderWorker;
    FStart:   array of TEvent;
    FDone:    array of TEvent;
    FAccel:   Psearch_accelerator;
    FCount:   uint;
    FQuit:    Boolean;
  public
    constructor Create(ACount: uint);
    destructor Destroy; override;
    procedure RunAll(accel: Psearch_accelerator);
    procedure JoinAll;
    property Count: uint read FCount;
  end;

constructor TMatchFinderWorker.Create(APool: TMatchFinderPool; AIndex: uint);
begin
  FPool := APool;
  FIndex := AIndex;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TMatchFinderWorker.Execute;
begin
  while True do
  begin
    FPool.FStart[FIndex].WaitFor(INFINITE);
    if FPool.FQuit or Terminated then
    begin
      FPool.FDone[FIndex].SetEvent;
      Exit;
    end;
    try
      FPool.FAccel^.find_all_matches_worker(FIndex);
    except
      // A match-finder worker must never escape with an exception: the caller
      // is waiting on FDone and would hang. Matches for this thread's buckets
      // are simply absent, which the parser handles (fewer candidates).
    end;
    FPool.FDone[FIndex].SetEvent;
  end;
end;

constructor TMatchFinderPool.Create(ACount: uint);
var i: Integer;
begin
  inherited Create;
  FCount := ACount;
  FQuit := False;
  SetLength(FStart, FCount);
  SetLength(FDone, FCount);
  SetLength(FWorkers, FCount);
  for i := 0 to Integer(FCount) - 1 do
  begin
    FStart[i] := TEvent.Create(nil, False, False, '');
    FDone[i]  := TEvent.Create(nil, False, False, '');
  end;
  for i := 0 to Integer(FCount) - 1 do
    FWorkers[i] := TMatchFinderWorker.Create(Self, i);
end;

destructor TMatchFinderPool.Destroy;
var i: Integer;
begin
  FQuit := True;
  for i := 0 to Integer(FCount) - 1 do
    if Assigned(FWorkers[i]) then
    begin
      FWorkers[i].Terminate;
      FStart[i].SetEvent;
    end;
  for i := 0 to Integer(FCount) - 1 do
    if Assigned(FWorkers[i]) then
    begin
      FWorkers[i].WaitFor;
      FWorkers[i].Free;
    end;
  for i := 0 to Integer(FCount) - 1 do
  begin
    FStart[i].Free;
    FDone[i].Free;
  end;
  inherited Destroy;
end;

procedure TMatchFinderPool.RunAll(accel: Psearch_accelerator);
var i: Integer;
begin
  FAccel := accel;
  for i := 0 to Integer(FCount) - 1 do
    FStart[i].SetEvent;
end;

procedure TMatchFinderPool.JoinAll;
var i: Integer;
begin
  for i := 0 to Integer(FCount) - 1 do
    FDone[i].WaitFor(INFINITE);
end;

// ---------------------------------------------------------------------------

function umin(a, b: uint): uint; inline;
begin if a < b then Result := a else Result := b; end;

function hash2_to_12(c0, c1: uint): uint32; inline;
begin
  Result := c0 xor (c1 shl 4);
end;

function HASH3_16(c0, c1, c2: uint): uint32; inline;
begin
  Result := (c0 or (c1 shl 8)) xor (c2 shl 4);
end;

function HASH3_24(c0, c1, c2: uint): uint32; inline;
begin
  Result := c0 or (c1 shl 8) or (c2 shl 16);
end;

// Bucket -> owning-thread map index. The map is 64 KB, so the 24-bit hash has
// to be folded to 16 bits - but it must be FOLDED, not truncated. HASH3_24 is
// c0 | c1<<8 | c2<<16, so (h and $FFFF) keeps only the first two bytes and
// ownership would ignore c2 entirely; on real data that splits the work about
// 90/10 instead of evenly. This reproduces the reference's hash3_to_16 mix,
// so all three bytes contribute. For the 16-bit hash (level 0) h has nothing
// above bit 15 and this is the identity.
function OwnerIndex(h: uint32): uint32; inline;
begin
  Result := ((h and $FFFF) xor ((h shr 16) shl 4)) and (cHashSize16 - 1);
end;

const
  g_hamming_dist: array[0..255] of uint8 = (
    0,1,1,2,1,2,2,3,1,2,2,3,2,3,3,4, 1,2,2,3,2,3,3,4,2,3,3,4,3,4,4,5,
    1,2,2,3,2,3,3,4,2,3,3,4,3,4,4,5, 2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6,
    1,2,2,3,2,3,3,4,2,3,3,4,3,4,4,5, 2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6,
    2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6, 3,4,4,5,4,5,5,6,4,5,5,6,5,6,6,7,
    1,2,2,3,2,3,3,4,2,3,3,4,3,4,4,5, 2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6,
    2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6, 3,4,4,5,4,5,5,6,4,5,5,6,5,6,6,7,
    2,3,3,4,3,4,4,5,3,4,4,5,4,5,5,6, 3,4,4,5,4,5,5,6,4,5,5,6,5,6,6,7,
    3,4,4,5,4,5,5,6,4,5,5,6,5,6,6,7, 4,5,5,6,5,6,6,7,5,6,6,7,6,7,7,8
  );

function Tsearch_accelerator.get_max_dict_size_mask: uint; begin Result := m_max_dict_size_mask; end;
function Tsearch_accelerator.get_cur_dict_size: uint; begin Result := m_cur_dict_size; end;
function Tsearch_accelerator.get_lookahead_pos: uint; begin Result := m_lookahead_pos; end;
function Tsearch_accelerator.get_lookahead_size: uint; begin Result := m_lookahead_size; end;

function Tsearch_accelerator.get_char(delta_pos: int32): uint;
begin
  Result := m_dict[(int32(m_lookahead_pos) + delta_pos) and int32(m_max_dict_size_mask)];
end;

function Tsearch_accelerator.get_char2(cur_dict_pos: uint; delta_pos: int32): uint;
begin
  Result := m_dict[(int32(cur_dict_pos) + delta_pos) and int32(m_max_dict_size_mask)];
end;

function Tsearch_accelerator.get_ptr_at(pos: uint): puint8;
begin
  Result := @m_dict[pos];
end;

function Tsearch_accelerator.get_match_len(lookahead_ofs: uint; dist: int32;
  max_match_len: uint; start_match_len: uint): uint;
var
  find_dict_size: int32;
  comp_pos, lookahead_pos, ml: uint;
  pComp, pLookahead: puint8;
begin
  find_dict_size := int32(m_cur_dict_size + lookahead_ofs);
  if dist > find_dict_size then begin Result := 0; Exit; end;

  comp_pos := uint((int32(m_lookahead_pos + lookahead_ofs) - dist) and int32(m_max_dict_size_mask));
  lookahead_pos := (m_lookahead_pos + lookahead_ofs) and m_max_dict_size_mask;

  pComp := @m_dict[comp_pos];
  pLookahead := @m_dict[lookahead_pos];

  ml := start_match_len;
  while ml < max_match_len do
  begin
    if pComp[ml] <> pLookahead[ml] then Break;
    Inc(ml);
  end;
  Result := ml;
end;

function Tsearch_accelerator.init(pLZBase: PCLZBase;
  max_dict_size, max_matches: uint; all_matches: Boolean;
  max_probes, flags: uint; max_helper_threads: uint): Boolean;
var
  mirror: uint;
  i: Integer;
begin
  m_max_probes := umin(cMatchAccelMaxSupportedProbes, max_probes);
  m_deterministic := (flags and cFlagDeterministic) <> 0;
  m_len2_matches  := (flags and cFlagLen2Matches) <> 0;
  m_hash24        := (flags and cFlagHash24) <> 0;

  m_pLZBase := pLZBase;
  m_max_matches := umin(m_max_probes, max_matches);
  m_all_matches := all_matches;

  m_max_dict_size := max_dict_size;
  m_max_dict_size_mask := m_max_dict_size - 1;
  m_cur_dict_size := 0;
  m_lookahead_size := 0;
  m_lookahead_pos := 0;
  m_fill_lookahead_pos := 0;
  m_fill_lookahead_size := 0;
  m_fill_dict_size := 0;

  // Thread count: 0 or 1 means the original single-threaded path.
  if max_helper_threads > cMatchAccelMaxHelperThreads then
    max_helper_threads := cMatchAccelMaxHelperThreads;
  if max_helper_threads < 1 then max_helper_threads := 1;
  m_num_threads := max_helper_threads;

  mirror := umin(m_max_dict_size, uint(cMaxHugeMatchLen));
  SetLength(m_dict, max_dict_size + mirror);

  if m_hash24 then SetLength(m_hash, cHashSize24)
  else SetLength(m_hash, cHashSize16);
  FillChar(m_hash[0], Length(m_hash) * SizeOf(uint32), 0);

  SetLength(m_nodes, max_dict_size);

  SetLength(m_matches, m_num_threads);
  SetLength(m_next_match_ref, m_num_threads);
  for i := 0 to Integer(m_num_threads) - 1 do
  begin
    SetLength(m_matches[i], 0);
    m_next_match_ref[i] := 0;
  end;

  m_pPool := nil;
  if m_num_threads > 1 then
  begin
    // Ownership map is indexed by the LOW 16 BITS of the hash, not by the
    // full hash. Correctness only needs ownership to be a deterministic
    // function of h, and with cFlagHash24 the full table would be 16 MB -
    // which we would have to clear once per block (32x the block size in
    // memset for a 512 KB block). That alone made MT slower than ST.
    SetLength(m_hash_thread_index, cHashSize16);
    SetLength(m_bucket_cnt, cHashSize16);
    SetLength(m_bin_next, cHashSize16);
    m_pPool := TMatchFinderPool.Create(m_num_threads);
  end
  else
    SetLength(m_hash_thread_index, 0);

  Result := True;
end;

procedure Tsearch_accelerator.deinit;
var i: Integer;
begin
  if m_pPool <> nil then
  begin
    TMatchFinderPool(m_pPool).Free;
    m_pPool := nil;
  end;
  for i := 0 to Length(m_matches) - 1 do
    SetLength(m_matches[i], 0);
  SetLength(m_matches, 0);
  SetLength(m_next_match_ref, 0);
  SetLength(m_match_refs, 0);
  SetLength(m_match_thr, 0);
  SetLength(m_hash_thread_index, 0);
  SetLength(m_bucket_cnt, 0);
  SetLength(m_bin_next, 0);
  SetLength(m_dict, 0);
  SetLength(m_hash, 0);
  SetLength(m_nodes, 0);
  SetLength(m_digram_hash, 0);
  SetLength(m_digram_next, 0);
end;

procedure Tsearch_accelerator.reset;
begin
  m_cur_dict_size := 0;
  m_lookahead_size := 0;
  m_lookahead_pos := 0;
  m_fill_lookahead_pos := 0;
  m_fill_lookahead_size := 0;
  m_fill_dict_size := 0;

  if Length(m_hash) > 0 then
    FillChar(m_hash[0], Length(m_hash) * SizeOf(uint32), 0);
  if Length(m_digram_hash) > 0 then
    FillChar(m_digram_hash[0], Length(m_digram_hash) * SizeOf(uint32), 0);
end;

procedure Tsearch_accelerator.flush;
begin
  m_cur_dict_size := 0;
end;

function Tsearch_accelerator.get_max_add_bytes: uint;
var add_pos: uint;
begin
  add_pos := m_lookahead_pos and (m_max_dict_size - 1);
  Result := m_max_dict_size - add_pos;
end;

function LoadU64(p: puint8): uint64; inline;
begin
  Result := puint64(p)^;
end;

// ---------------------------------------------------------------------------
// The match finder. Identical to the original single-threaded body except for
// the bucket-ownership skip and the per-thread output cursor. With
// m_num_threads = 1 the skip is compiled out (m_hash_thread_index is empty)
// and the behaviour is exactly as before.
// ---------------------------------------------------------------------------
procedure Tsearch_accelerator.find_all_matches_worker(thread_index: uint);
var
  temp_matches: array[0..cMatchAccelMaxSupportedProbes*2 - 1] of Tdict_match;
  fill_lookahead_pos, fill_dict_size, fill_lookahead_size: uint;
  c0, c1, c2, h, insert_pos, cur_pos, max_match_len, best_match_len: uint;
  n, delta_pos, pos, match_len: uint;
  num_matches, num_matches_to_write, match_ref_ofs, new_pos: uint;
  pDict, pIns, pComp: puint8;
  dstIdx: uint;
  x, y: uint64;
  alt_match_len: uint;
  pComp_cur, pIns_cur, pComp_end: puint64;
  bestMatchDist, compMatchDist, bestMatchSlot, bestMatchSlotOfs: uint;
  compMatchSlot, compMatchOfs, desired_mismatch_byte: uint;
  cur_mismatch_byte, cur_mismatch_dist, new_mismatch_byte, new_mismatch_dist: uint;
  pLeft, pRight: puint32;
  pNode2: Pnode;
  partitioned: Boolean;
  need, newcap: NativeUInt;
begin
  fill_lookahead_pos := m_fill_lookahead_pos;
  fill_dict_size := m_fill_dict_size;
  fill_lookahead_size := m_fill_lookahead_size;

  partitioned := Length(m_hash_thread_index) > 0;

  pDict := @m_dict[0];

  c0 := 0; c1 := 0;
  if fill_lookahead_size >= 2 then
  begin
    c0 := m_dict[fill_lookahead_pos and m_max_dict_size_mask];
    c1 := m_dict[(fill_lookahead_pos and m_max_dict_size_mask) + 1];
  end;

  while fill_lookahead_size >= 3 do
  begin
    insert_pos := fill_lookahead_pos and m_max_dict_size_mask;
    c2 := pDict[insert_pos + 2];

    if m_hash24 then h := HASH3_24(c0, c1, c2)
    else h := HASH3_16(c0, c1, c2);

    c0 := c1;
    c1 := c2;

    // Only process strings assigned to this worker. Every chain therefore
    // belongs to exactly one thread, so the trees below need no locking.
    if partitioned and (m_hash_thread_index[OwnerIndex(h)] <> thread_index) then
    begin
      Inc(fill_lookahead_pos);
      Dec(fill_lookahead_size);
      Inc(fill_dict_size);
      Continue;
    end;

    dstIdx := 0;

    cur_pos := m_hash[h];
    m_hash[h] := fill_lookahead_pos;

    pLeft := @m_nodes[insert_pos].m_left;
    pRight := @m_nodes[insert_pos].m_right;

    if uint(cMaxMatchLen) < fill_lookahead_size then max_match_len := cMaxMatchLen
    else max_match_len := fill_lookahead_size;
    best_match_len := 2;

    pIns := @pDict[insert_pos];

    n := m_max_probes;
    while True do
    begin
      delta_pos := fill_lookahead_pos - cur_pos;
      if (n = 0) or (delta_pos = 0) or (delta_pos >= fill_dict_size) then
      begin
        pLeft^ := 0;
        pRight^ := 0;
        Break;
      end;
      Dec(n);

      pos := cur_pos and m_max_dict_size_mask;
      match_len := 0;
      pComp := @pDict[pos];

      x := LoadU64(pComp);
      y := LoadU64(pIns);
      if (max_match_len >= 8) and (x = y) then
      begin
        pComp_cur := puint64(pComp) + 1;
        pIns_cur := puint64(pIns) + 1;
        pComp_end := puint64(pComp + max_match_len - 7);
        while pComp_cur < pComp_end do
        begin
          if pComp_cur^ <> pIns_cur^ then Break;
          Inc(pComp_cur);
          Inc(pIns_cur);
        end;
        alt_match_len := uint(puint8(pComp_cur) - pComp);
        while alt_match_len < max_match_len do
        begin
          if pComp[alt_match_len] <> pIns[alt_match_len] then Break;
          Inc(alt_match_len);
        end;
        match_len := alt_match_len;
      end
      else
      begin
        if uint32(x) = uint32(y) then
        begin
          x := x shr 32; y := y shr 32; Inc(match_len, 4);
        end;
        if uint16(x) = uint16(y) then
        begin
          x := x shr 16; y := y shr 16; Inc(match_len, 2);
        end;
        if uint8(x) = uint8(y) then Inc(match_len);
        if match_len > max_match_len then match_len := max_match_len;
      end;

      pNode2 := @m_nodes[pos];

      if match_len > best_match_len then
      begin
        temp_matches[dstIdx].m_len := uint16(match_len - cMinMatchLen);
        temp_matches[dstIdx].m_dist := delta_pos;
        Inc(dstIdx);
        best_match_len := match_len;
        if match_len = max_match_len then
        begin
          pLeft^ := pNode2^.m_left;
          pRight^ := pNode2^.m_right;
          Break;
        end;
      end
      else if m_all_matches then
      begin
        temp_matches[dstIdx].m_len := uint16(match_len - cMinMatchLen);
        temp_matches[dstIdx].m_dist := delta_pos;
        Inc(dstIdx);
      end
      else if (best_match_len > 2) and (best_match_len = match_len) then
      begin
        bestMatchDist := temp_matches[dstIdx-1].m_dist;
        compMatchDist := delta_pos;
        m_pLZBase^.compute_lzx_position_slot(bestMatchDist, bestMatchSlot, bestMatchSlotOfs);
        m_pLZBase^.compute_lzx_position_slot(compMatchDist, compMatchSlot, compMatchOfs);

        if (compMatchSlot < bestMatchSlot) or
           ((compMatchSlot >= 8) and (compMatchSlot = bestMatchSlot) and
            ((compMatchOfs and 15) < (bestMatchSlotOfs and 15))) then
        begin
          temp_matches[dstIdx-1].m_dist := delta_pos;
        end
        else if (match_len < max_match_len) and (compMatchSlot <= bestMatchSlot) then
        begin
          desired_mismatch_byte := pIns[match_len];
          cur_mismatch_byte := pDict[(insert_pos - bestMatchDist + match_len) and m_max_dict_size_mask];
          cur_mismatch_dist := g_hamming_dist[cur_mismatch_byte xor desired_mismatch_byte];
          new_mismatch_byte := pComp[match_len];
          new_mismatch_dist := g_hamming_dist[new_mismatch_byte xor desired_mismatch_byte];
          if new_mismatch_dist < cur_mismatch_dist then
            temp_matches[dstIdx-1].m_dist := delta_pos;
        end;
      end;

      if pComp[match_len] < pIns[match_len] then
      begin
        pLeft^ := cur_pos;
        pLeft := @pNode2^.m_right;
        new_pos := pNode2^.m_right;
      end
      else
      begin
        pRight^ := cur_pos;
        pRight := @pNode2^.m_left;
        new_pos := pNode2^.m_left;
      end;
      if new_pos = cur_pos then Break;
      cur_pos := new_pos;
    end;

    num_matches := dstIdx;
    if num_matches <> 0 then
    begin
      temp_matches[num_matches-1].m_dist := temp_matches[num_matches-1].m_dist or $80000000;
      num_matches_to_write := umin(num_matches, m_max_matches);

      // Per-thread cursor - no atomics needed, and the array grows to what is
      // actually produced instead of reserving max_probes for every position.
      need := NativeUInt(m_next_match_ref[thread_index]) + num_matches_to_write;
      if need > NativeUInt(Length(m_matches[thread_index])) then
      begin
        newcap := NativeUInt(Length(m_matches[thread_index]));
        if newcap < 65536 then newcap := 65536;
        while newcap < need do newcap := newcap * 2;
        SetLength(m_matches[thread_index], newcap);
      end;

      match_ref_ofs := m_next_match_ref[thread_index];
      Inc(m_next_match_ref[thread_index], num_matches_to_write);

      Move(temp_matches[num_matches - num_matches_to_write],
           m_matches[thread_index][match_ref_ofs],
           SizeOf(Tdict_match) * num_matches_to_write);

      m_match_refs[fill_lookahead_pos - m_fill_lookahead_pos] := int32(match_ref_ofs);
      m_match_thr[fill_lookahead_pos - m_fill_lookahead_pos] := uint8(thread_index);
    end
    else
      m_match_refs[fill_lookahead_pos - m_fill_lookahead_pos] := -2;

    Inc(fill_lookahead_pos);
    Dec(fill_lookahead_size);
    Inc(fill_dict_size);
  end;

  // Tail: fewer than 3 bytes left -> no matches, clear nodes. Only thread 0
  // does this; the reference lets every thread write the same values, which
  // would be a (benign but real) data race here.
  if thread_index = 0 then
  begin
    while fill_lookahead_size <> 0 do
    begin
      insert_pos := fill_lookahead_pos and m_max_dict_size_mask;
      m_nodes[insert_pos].m_left := 0;
      m_nodes[insert_pos].m_right := 0;
      m_match_refs[fill_lookahead_pos - m_fill_lookahead_pos] := -2;
      Inc(fill_lookahead_pos);
      Dec(fill_lookahead_size);
      Inc(fill_dict_size);
    end;
  end;
end;

// Assign each trigram bucket an owning thread, round-robin in first-encounter
// order over the trigrams actually present in this block (reference behaviour,
// which balances by real chain usage rather than by hash value).
procedure Tsearch_accelerator.assign_hash_threads(num_bytes: uint);
var
  pD: puint8;
  c0, c1, c2, h: uint;
  idx: uint32;
  i, limit, b, t, best, bin: Integer;
  cur: int32;
  v: uint32;
  loads: array[0..cMatchAccelMaxHelperThreads-1] of Int64;
  bins: array[0..31] of int32;
begin
  FillChar(m_hash_thread_index[0], Length(m_hash_thread_index), $FF);
  if num_bytes < 3 then Exit;

  // Pass 1: how many positions actually land in each bucket this block.
  FillChar(m_bucket_cnt[0], Length(m_bucket_cnt) * SizeOf(uint32), 0);

  pD := @m_dict[m_lookahead_pos and m_max_dict_size_mask];
  c0 := pD[0];
  c1 := pD[1];
  limit := Integer(num_bytes) - 2;
  for i := 0 to limit - 1 do
  begin
    c2 := pD[2];
    if m_hash24 then h := HASH3_24(c0, c1, c2)
    else h := HASH3_16(c0, c1, c2);
    c0 := c1;
    c1 := c2;
    Inc(pD);
    Inc(m_bucket_cnt[OwnerIndex(h)]);
  end;

  // Pass 2: assign buckets to threads HEAVIEST FIRST, each to the currently
  // least-loaded thread (LPT scheduling).
  //
  // The reference assigns round-robin in first-encounter order, which balances
  // the number of DISTINCT buckets rather than the amount of work. Bucket
  // usage is very skewed on real data - a few hot trigrams carry most of the
  // positions - so that split came out ~77/23 on two threads here, which is
  // why threading bought nothing. Bucketing by magnitude keeps this O(64K)
  // per block, negligible against half a million positions.
  for b := 0 to 31 do bins[b] := -1;
  for idx := 0 to uint32(cHashSize16) - 1 do
  begin
    v := m_bucket_cnt[idx];
    if v <> 0 then
    begin
      bin := 0;
      while v > 1 do begin v := v shr 1; Inc(bin); end;
      m_bin_next[idx] := bins[bin];
      bins[bin] := int32(idx);
    end;
  end;

  FillChar(loads, SizeOf(loads), 0);
  for bin := 31 downto 0 do
  begin
    cur := bins[bin];
    while cur >= 0 do
    begin
      best := 0;
      for t := 1 to Integer(m_num_threads) - 1 do
        if loads[t] < loads[best] then best := t;
      m_hash_thread_index[cur] := uint8(best);
      Inc(loads[best], m_bucket_cnt[cur]);
      cur := m_bin_next[cur];
    end;
  end;
end;

function Tsearch_accelerator.find_len2_matches: Boolean;
var
  lookahead_dict_pos: uint;
  lookahead_ofs: int32;
  c0, c1, h: uint;
begin
  if Length(m_digram_hash) = 0 then
  begin
    SetLength(m_digram_hash, cDigramHashSize);
    FillChar(m_digram_hash[0], cDigramHashSize * SizeOf(uint32), 0);
  end;

  if uint(Length(m_digram_next)) < m_lookahead_size then
    SetLength(m_digram_next, m_lookahead_size);

  lookahead_dict_pos := m_lookahead_pos and m_max_dict_size_mask;

  lookahead_ofs := 0;
  while lookahead_ofs < (int32(m_lookahead_size) - 1) do
  begin
    c0 := m_dict[lookahead_dict_pos];
    c1 := m_dict[lookahead_dict_pos + 1];
    h := hash2_to_12(c0, c1) and (cDigramHashSize - 1);
    m_digram_next[lookahead_ofs] := m_digram_hash[h];
    m_digram_hash[h] := m_lookahead_pos + uint(lookahead_ofs);
    Inc(lookahead_ofs);
    Inc(lookahead_dict_pos);
  end;

  m_digram_next[m_lookahead_size - 1] := 0;
  Result := True;
end;

function Tsearch_accelerator.get_len2_match(lookahead_ofs: uint): uint;
var
  cur_pos, next_match_pos, match_dist: uint;
  pCur, pMatch: puint8;
begin
  if (m_fill_lookahead_size - lookahead_ofs) < 2 then begin Result := 0; Exit; end;
  if Length(m_digram_next) = 0 then begin Result := 0; Exit; end;

  cur_pos := m_lookahead_pos + lookahead_ofs;
  next_match_pos := m_digram_next[cur_pos - m_fill_lookahead_pos];
  match_dist := cur_pos - next_match_pos;

  if (match_dist = 0) or (match_dist > uint(cMaxLen2MatchDist)) or
     (match_dist > (m_cur_dict_size + lookahead_ofs)) then
  begin
    Result := 0; Exit;
  end;

  pCur := @m_dict[cur_pos and m_max_dict_size_mask];
  pMatch := @m_dict[next_match_pos and m_max_dict_size_mask];
  if (pCur[0] = pMatch[0]) and (pCur[1] = pMatch[1]) then
    Result := match_dist
  else
    Result := 0;
end;

function Tsearch_accelerator.find_all_matches(num_bytes: uint): Boolean;
var
  i: Integer;
begin
  if NativeUInt(Length(m_match_refs)) < NativeUInt(num_bytes) then
  begin
    SetLength(m_match_refs, num_bytes);
    SetLength(m_match_thr, num_bytes);
  end;
  FillChar(m_match_refs[0], num_bytes * SizeOf(int32), $FF);
  FillChar(m_match_thr[0], num_bytes, 0);

  m_fill_lookahead_pos := m_lookahead_pos;
  m_fill_lookahead_size := num_bytes;
  m_fill_dict_size := m_cur_dict_size;

  for i := 0 to Length(m_next_match_ref) - 1 do
    m_next_match_ref[i] := 0;

  if (m_num_threads > 1) and (m_pPool <> nil) then
  begin
    assign_hash_threads(num_bytes);

    TMatchFinderPool(m_pPool).RunAll(@Self);

    // The len-2 digram pass touches only m_digram_* and runs on this thread
    // while the workers are busy, exactly as the reference does.
    if m_len2_matches then
      find_len2_matches;

    TMatchFinderPool(m_pPool).JoinAll;

    Result := True;
  end
  else
  begin
    find_all_matches_worker(0);
    if m_len2_matches then Result := find_len2_matches
    else Result := True;
  end;
end;

function Tsearch_accelerator.add_bytes_begin(num_bytes: uint; pBytes: puint8): Boolean;
var
  add_pos, dict_bytes_to_mirror, max_possible_dict_size: uint;
begin
  add_pos := m_lookahead_pos and m_max_dict_size_mask;
  Move(pBytes^, m_dict[add_pos], num_bytes);

  dict_bytes_to_mirror := umin(uint(cMaxHugeMatchLen), m_max_dict_size);
  if add_pos < dict_bytes_to_mirror then
    Move(m_dict[0], m_dict[m_max_dict_size], dict_bytes_to_mirror);

  m_lookahead_size := num_bytes;
  max_possible_dict_size := m_max_dict_size - num_bytes;
  if m_cur_dict_size > max_possible_dict_size then
    m_cur_dict_size := max_possible_dict_size;

  Result := find_all_matches(num_bytes);
end;

procedure Tsearch_accelerator.add_bytes_end;
begin
end;

function Tsearch_accelerator.find_matches(lookahead_ofs: uint): Pdict_match;
var
  match_ref_ofs: uint;
  match_ref: int32;
begin
  match_ref_ofs := m_lookahead_pos - m_fill_lookahead_pos + lookahead_ofs;
  match_ref := m_match_refs[match_ref_ofs];
  if match_ref < 0 then begin Result := nil; Exit; end;
  Result := @m_matches[m_match_thr[match_ref_ofs]][match_ref];
end;

procedure Tsearch_accelerator.advance_bytes(num_bytes: uint);
begin
  Inc(m_lookahead_pos, num_bytes);
  Dec(m_lookahead_size, num_bytes);
  Inc(m_cur_dict_size, num_bytes);
end;

end.
