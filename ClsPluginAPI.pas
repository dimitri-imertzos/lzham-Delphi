unit ClsPluginAPI;


interface

const
  CLS_CAP_NONE   = 0;
  CLS_CAP_ENCODE = 1;
  CLS_CAP_DECODE = 2;

  CLS_OPERATOR_PRECOMP  = 1;
  CLS_OPERATOR_PREPROC  = 2;
  CLS_OPERATOR_COMPRESS = 3;

type
  TReturnCapabilities = function: Integer; cdecl;
  TReturnOperator     = function: Integer; cdecl;

  TGetArgCount = function: Integer; cdecl;

  TGetArg = function(
    Index: Integer;
    Buffer: PChar;
    BufferSize: Integer
  ): Integer; cdecl;

implementation

end.

