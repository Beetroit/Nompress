## Minimal Win32 FFI bindings for native Windows GUI without external dependencies.

type
  HWND* = pointer
  HINSTANCE* = pointer
  HMODULE* = pointer
  HMENU* = pointer
  HICON* = pointer
  HCURSOR* = pointer
  HBRUSH* = pointer
  HFONT* = pointer
  HDC* = pointer
  HANDLE* = pointer
  HDROP* = pointer
  LPARAM* = int
  WPARAM* = uint
  LRESULT* = int
  ATOM* = uint16
  WINBOOL* = int32
  UINT* = uint32
  DWORD* = uint32
  WORD* = uint16
  WNDPROC* = proc(hwnd: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall.}

  POINT* = object
    x*: int32
    y*: int32

  MSG* = object
    hwnd*: HWND
    message*: UINT
    wParam*: WPARAM
    lParam*: LPARAM
    time*: DWORD
    pt*: POINT

  WNDCLASSEXW* = object
    cbSize*: UINT
    style*: UINT
    lpfnWndProc*: WNDPROC
    cbClsExtra*: int32
    cbWndExtra*: int32
    hInstance*: HINSTANCE
    hIcon*: HICON
    hCursor*: HCURSOR
    hbrBackground*: HBRUSH
    lpszMenuName*: WideCString
    lpszClassName*: WideCString
    hIconSm*: HICON

  TInitCommonControlsEx* = object
    dwSize*: DWORD
    dwICC*: DWORD

  OPENFILENAMEW* = object
    lStructSize*: DWORD
    hwndOwner*: HWND
    hInstance*: HINSTANCE
    lpstrFilter*: WideCString
    lpstrCustomFilter*: WideCString
    nMaxCustFilter*: DWORD
    nFilterIndex*: DWORD
    lpstrFile*: WideCString
    nMaxFile*: DWORD
    lpstrFileTitle*: WideCString
    nMaxFileTitle*: DWORD
    lpstrInitialDir*: WideCString
    lpstrTitle*: WideCString
    Flags*: DWORD
    nFileOffset*: WORD
    nFileExtension*: WORD
    lpstrDefExt*: WideCString
    lCustData*: LPARAM
    lpfnHook*: pointer
    lpTemplateName*: WideCString
    pvReserved*: pointer
    dwReserved*: DWORD
    FlagsEx*: DWORD

const
  CS_HREDRAW* = 0x0002'u32
  CS_VREDRAW* = 0x0001'u32

  WS_OVERLAPPEDWINDOW* = 0x00CF0000'u32
  WS_MINIMIZEBOX*      = 0x00020000'u32
  WS_MAXIMIZEBOX*      = 0x00010000'u32
  WS_THICKFRAME*       = 0x00040000'u32
  WS_VISIBLE*          = 0x10000000'u32
  WS_CHILD*            = 0x40000000'u32
  WS_TABSTOP*          = 0x00010000'u32
  WS_BORDER*           = 0x00800000'u32
  WS_VSCROLL*          = 0x00200000'u32
  WS_GROUP*            = 0x00020000'u32

  WS_EX_CLIENTEDGE*    = 0x00000200'u32
  WS_EX_ACCEPTFILES*   = 0x00000010'u32

  BS_PUSHBUTTON*       = 0x00000000'u32
  BS_DEFPUSHBUTTON*    = 0x00000001'u32
  BS_AUTOCHECKBOX*     = 0x00000003'u32
  BS_GROUPBOX*         = 0x00000007'u32
  BM_GETCHECK*         = 0x00F0'u32
  BM_SETCHECK*         = 0x00F1'u32
  BST_CHECKED*         = 1
  BST_UNCHECKED*       = 0

  ES_AUTOHSCROLL*      = 0x0080'u32
  ES_READONLY*         = 0x0800'u32

  CBS_DROPDOWNLIST*    = 0x0003'u32
  CB_ADDSTRING*        = 0x0143'u32
  CB_RESETCONTENT*     = 0x014B'u32
  CB_SETCURSEL*        = 0x014E'u32
  CB_GETCURSEL*        = 0x0147'u32
  CBN_SELCHANGE*       = 1

  EN_CHANGE*           = 0x0300
  EN_KILLFOCUS*        = 0x0200
  BN_CLICKED*          = 0

  TBS_HORZ*            = 0x0000'u32
  TBS_AUTOTICKS*       = 0x0001'u32
  TBM_GETPOS*          = 0x0400'u32
  TBM_SETPOS*          = 0x0405'u32
  TBM_SETRANGEMIN*     = 0x0407'u32
  TBM_SETRANGEMAX*     = 0x0408'u32

  PBS_SMOOTH*          = 0x01'u32
  PBM_SETRANGE32*      = 0x0406'u32
  PBM_SETPOS*          = 0x0402'u32

  WM_CREATE*           = 0x0001'u32
  WM_DESTROY*          = 0x0002'u32
  WM_SETFONT*          = 0x0030'u32
  WM_COMMAND*          = 0x0111'u32
  WM_HSCROLL*          = 0x0114'u32
  WM_DROPFILES*        = 0x0233'u32
  WM_APP*              = 0x8000'u32

  CW_USEDEFAULT*       = cast[int32](0x80000000'u32)
  SW_SHOW*             = 5'i32
  SW_HIDE*             = 0'i32
  COLOR_WINDOW*        = 5
  COLOR_BTNFACE*       = 15
  IDC_ARROW*           = cast[WideCString](32512)
  IDI_APPLICATION*     = cast[WideCString](32512)

  ICC_STANDARD_CLASSES* = 0x00004000'u32
  ICC_PROGRESS_CLASS*   = 0x00000020'u32
  ICC_BAR_CLASSES*      = 0x00000004'u32

  OFN_FILEMUSTEXIST*   = 0x00001000'u32
  OFN_PATHMUSTEXIST*   = 0x00000800'u32
  OFN_OVERWRITEPROMPT* = 0x00000002'u32
  OFN_NOCHANGEDIR*     = 0x00000008'u32
  OFN_ALLOWMULTISELECT* = 0x00000200'u32
  OFN_EXPLORER*        = 0x00080000'u32

  MB_OK*               = 0x00000000'u32
  MB_ICONERROR*        = 0x00000010'u32
  MB_ICONINFORMATION*  = 0x00000040'u32

  PROCESS_TERMINATE*   = 0x0001'u32
  DEFAULT_GUI_FONT*    = 17'i32

proc GetModuleHandleW*(lpModuleName: WideCString): HMODULE {.stdcall, dynlib: "kernel32", importc.}
proc GetConsoleWindow*(): HWND {.stdcall, dynlib: "kernel32", importc.}
proc GetConsoleProcessList*(lpdwProcessList: ptr DWORD, dwProcessCount: DWORD): DWORD {.stdcall, dynlib: "kernel32", importc.}
proc OpenProcess*(dwDesiredAccess: DWORD, bInheritHandle: WINBOOL, dwProcessId: DWORD): HANDLE {.stdcall, dynlib: "kernel32", importc.}
proc TerminateProcess*(hProcess: HANDLE, uExitCode: UINT): WINBOOL {.stdcall, dynlib: "kernel32", importc.}
proc CloseHandle*(hObject: HANDLE): WINBOOL {.stdcall, dynlib: "kernel32", importc.}

proc RegisterClassExW*(lpwcx: ptr WNDCLASSEXW): ATOM {.stdcall, dynlib: "user32", importc.}
proc CreateWindowExW*(
  dwExStyle: DWORD, lpClassName: WideCString, lpWindowName: WideCString,
  dwStyle: DWORD, X, Y, nWidth, nHeight: int32,
  hWndParent: HWND, hMenu: HMENU, hInstance: HINSTANCE, lpParam: pointer
): HWND {.stdcall, dynlib: "user32", importc.}
proc DefWindowProcW*(hWnd: HWND, Msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall, dynlib: "user32", importc.}
proc ShowWindow*(hWnd: HWND, nCmdShow: int32): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc UpdateWindow*(hWnd: HWND): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc GetMessageW*(lpMsg: ptr MSG, hWnd: HWND, wMsgFilterMin, wMsgFilterMax: UINT): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc TranslateMessage*(lpMsg: ptr MSG): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc DispatchMessageW*(lpMsg: ptr MSG): LRESULT {.stdcall, dynlib: "user32", importc.}
proc PostQuitMessage*(nExitCode: int32) {.stdcall, dynlib: "user32", importc.}
proc PostMessageW*(hWnd: HWND, Msg: UINT, wParam: WPARAM, lParam: LPARAM): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc SendMessageW*(hWnd: HWND, Msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall, dynlib: "user32", importc.}
proc SetWindowTextW*(hWnd: HWND, lpString: WideCString): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc GetWindowTextLengthW*(hWnd: HWND): int32 {.stdcall, dynlib: "user32", importc.}
proc GetWindowTextW*(hWnd: HWND, lpString: WideCString, nMaxCount: int32): int32 {.stdcall, dynlib: "user32", importc.}
proc EnableWindow*(hWnd: HWND, bEnable: WINBOOL): WINBOOL {.stdcall, dynlib: "user32", importc.}
proc LoadCursorW*(hInstance: HINSTANCE, lpCursorName: WideCString): HCURSOR {.stdcall, dynlib: "user32", importc.}
proc LoadIconW*(hInstance: HINSTANCE, lpIconName: WideCString): HICON {.stdcall, dynlib: "user32", importc.}
proc MessageBoxW*(hWnd: HWND, lpText, lpCaption: WideCString, uType: UINT): int32 {.stdcall, dynlib: "user32", importc.}
proc IsDialogMessageW*(hDlg: HWND, lpMsg: ptr MSG): WINBOOL {.stdcall, dynlib: "user32", importc.}

proc GetStockObject*(i: int32): HANDLE {.stdcall, dynlib: "gdi32", importc.}
proc CreateFontW*(
  cHeight, cWidth, cEscapement, cOrientation, cWeight: int32,
  bItalic, bUnderline, bStrikeOut, iCharSet, iOutPrecision,
  iClipPrecision, iQuality, iPitchAndFamily: DWORD,
  pszFaceName: WideCString
): HFONT {.stdcall, dynlib: "gdi32", importc.}
proc DeleteObject*(ho: HANDLE): WINBOOL {.stdcall, dynlib: "gdi32", importc.}

proc InitCommonControlsEx*(picce: ptr TInitCommonControlsEx): WINBOOL {.stdcall, dynlib: "comctl32", importc.}

proc GetOpenFileNameW*(lpofn: ptr OPENFILENAMEW): WINBOOL {.stdcall, dynlib: "comdlg32", importc.}
proc GetSaveFileNameW*(lpofn: ptr OPENFILENAMEW): WINBOOL {.stdcall, dynlib: "comdlg32", importc.}

proc DragAcceptFiles*(hWnd: HWND, fAccept: WINBOOL) {.stdcall, dynlib: "shell32", importc.}
proc DragQueryFileW*(hDrop: HDROP, iFile: UINT, lpszFile: WideCString, cch: UINT): UINT {.stdcall, dynlib: "shell32", importc.}
proc DragFinish*(hDrop: HDROP) {.stdcall, dynlib: "shell32", importc.}
proc ShellExecuteW*(hwnd: HWND, lpOperation, lpFile, lpParameters, lpDirectory: WideCString, nShowCmd: int32): HINSTANCE {.stdcall, dynlib: "shell32", importc.}

proc loword*(x: WPARAM): uint16 {.inline.} = uint16(x and 0xFFFF'u)
proc hiword*(x: WPARAM): uint16 {.inline.} = uint16((x shr 16) and 0xFFFF'u)

proc getText*(hwnd: HWND): string =
  let n = GetWindowTextLengthW(hwnd)
  if n <= 0: return ""
  var buf = newWideCString("", n + 1)
  discard GetWindowTextW(hwnd, buf, n + 1)
  return $buf

proc setText*(hwnd: HWND, s: string) =
  discard SetWindowTextW(hwnd, newWideCString(s))
