unit LZHAM_Checksum;
{
  LZHAM_Checksum.pas

  Ported verbatim from lzham_checksum.cpp / lzham_checksum.h.
    - adler32 : stb.h public-domain implementation (blocklen 5552, mod 65521)
    - crc32   : Karl Malbrain's compact nibble-table CRC-32 with pre/post
                conditioning (init 0, ~crc in/out).

  Byte-exact fidelity required: these values are written into and verified from
  LZHAM streams. Do NOT substitute a stock zlib crc32/adler32 - the crc32 here
  is the reflected nibble-table variant and matches zlib's polynomial result,
  but we port the exact reference code to remove any doubt.

  Target: FPC 3.2.2.
}

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}
{$Q-}
{$R-}
{$Pointermath on}
interface

uses
  LZHAM_Types;

const
  cInitAdler32 = uint32(1);
  cInitCRC32   = uint32(0);

// adler32(pBuf, buflen, adler) - pass cInitAdler32 as the seed for a fresh run.
// pBuf = nil returns cInitAdler32 (matches the reference !pBuf guard).
function LZHAM_adler32(pBuf: Pointer; buflen: NativeUInt;
  adler: uint32 = cInitAdler32): uint32;

// crc32(crc, ptr, buf_len) - pass cInitCRC32 as the seed for a fresh run.
// ptr = nil returns cInitCRC32 (matches the reference !ptr guard).
function LZHAM_crc32(crc: uint32; ptr: puint8; buf_len: NativeUInt): uint32;

implementation

const
  ADLER_MOD = 65521;

function LZHAM_adler32(pBuf: Pointer; buflen: NativeUInt; adler: uint32): uint32;
var
  buffer: puint8;
  s1, s2: uint32;   // 'unsigned long' in the reference; 32-bit is sufficient
                    // because values are reduced mod 65521 every <=5552 bytes,
                    // so s1,s2 < 65521 + 5552*255 < 2^32 - no overflow.
  blocklen: NativeUInt;
  i: NativeUInt;
begin
  if pBuf = nil then
  begin
    Result := cInitAdler32;
    Exit;
  end;

  buffer := puint8(pBuf);
  s1 := adler and $FFFF;
  s2 := adler shr 16;

  blocklen := buflen mod 5552;
  while buflen <> 0 do
  begin
    i := 0;
    // 8-way unrolled inner loop (kept for fidelity; effect is identical to a
    // simple loop, but preserved to match the reference exactly).
    while (i + 7) < blocklen do
    begin
      s1 := s1 + buffer[0]; s2 := s2 + s1;
      s1 := s1 + buffer[1]; s2 := s2 + s1;
      s1 := s1 + buffer[2]; s2 := s2 + s1;
      s1 := s1 + buffer[3]; s2 := s2 + s1;
      s1 := s1 + buffer[4]; s2 := s2 + s1;
      s1 := s1 + buffer[5]; s2 := s2 + s1;
      s1 := s1 + buffer[6]; s2 := s2 + s1;
      s1 := s1 + buffer[7]; s2 := s2 + s1;
      Inc(buffer, 8);
      Inc(i, 8);
    end;

    while i < blocklen do
    begin
      s1 := s1 + buffer^; s2 := s2 + s1;
      Inc(buffer);
      Inc(i);
    end;

    s1 := s1 mod ADLER_MOD;
    s2 := s2 mod ADLER_MOD;
    buflen := buflen - blocklen;
    blocklen := 5552;
  end;

  Result := (s2 shl 16) + s1;
end;

const
  s_crc32: array[0..15] of uint32 = (
    $00000000, $1db71064, $3b6e20c8, $26d930ac, $76dc4190, $6b6b51f4, $4db26158, $5005713c,
    uint32($edb88320), uint32($f00f9344), uint32($d6d6a3e8), uint32($cb61b38c),
    uint32($9b64c2b0), uint32($86d3d2d4), uint32($a00ae278), uint32($bdbdf21c)
  );

function LZHAM_crc32(crc: uint32; ptr: puint8; buf_len: NativeUInt): uint32;
var
  b: uint8;
begin
  if ptr = nil then
  begin
    Result := cInitCRC32;
    Exit;
  end;

  crc := not crc;
  while buf_len <> 0 do
  begin
    Dec(buf_len);
    b := ptr^;
    Inc(ptr);
    crc := (crc shr 4) xor s_crc32[(crc and $F) xor (b and $F)];
    crc := (crc shr 4) xor s_crc32[(crc and $F) xor (b shr 4)];
  end;
  Result := not crc;
end;

end.
