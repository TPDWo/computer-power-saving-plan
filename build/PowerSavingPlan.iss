#ifndef AppVersion
  #define AppVersion "1.0.2"
#endif
#ifndef AppNumericVersion
  #define AppNumericVersion AppVersion + ".0"
#endif
#ifndef SourceDir
  #define SourceDir "stage\app"
#endif
#ifndef OutputDir
  #define OutputDir "dist\installer"
#endif

[Setup]
AppId={{6D2F7B5A-1B7C-4C0E-8B2F-2F5D3A1C9E11}
AppName=PowerSavingPlan
AppVersion={#AppVersion}
AppVerName=PowerSavingPlan {#AppVersion}
AppPublisher=PowerSavingPlan
VersionInfoVersion={#AppNumericVersion}
VersionInfoProductVersion={#AppNumericVersion}
VersionInfoProductName=PowerSavingPlan
VersionInfoDescription=PowerSavingPlan installer
DefaultDirName={autopf}\PowerSavingPlan
DefaultGroupName=PowerSavingPlan
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=PowerSavingPlan-Setup-{#AppVersion}
SetupIconFile={#SourceDir}\PowerSavingIcon.ico
UninstallDisplayIcon={app}\PowerSavingPlan.exe
UninstallDisplayName=PowerSavingPlan
LicenseFile={#SourceDir}\LICENSE
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加快捷方式："; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Run]
Filename: "{app}\PowerSavingPlan.exe"; Description: "启动 PowerSavingPlan"; Flags: nowait postinstall skipifsilent runasoriginaluser

[Code]
var
  ImportDataPage: TWizardPage;
  ImportDirEdit: TNewEdit;
  ImportBrowseButton: TNewButton;

function QuoteArg(const Value: String): String;
var
  Clean: String;
  TrailingBackslashes: Integer;
begin
  // 路径不允许包含双引号；末尾反斜杠必须翻倍，否则会转义结尾引号并吞掉后续参数。
  Clean := Value;
  StringChangeEx(Clean, '"', '', True);
  TrailingBackslashes := 0;
  while (Length(Clean) - TrailingBackslashes > 0) and (Clean[Length(Clean) - TrailingBackslashes] = '\') do
    TrailingBackslashes := TrailingBackslashes + 1;
  Result := '"' + Clean + StringOfChar('\', TrailingBackslashes) + '"';
end;

procedure ImportBrowseClick(Sender: TObject);
var
  ShellApp: Variant;
  Folder: Variant;
  Selected: String;
begin
  try
    ShellApp := CreateOleObject('Shell.Application');
    Folder := ShellApp.BrowseForFolder(0, '选择旧版程序目录（取消则跳过导入）', 0, '');
    if not VarIsNull(Folder) then
    begin
      Selected := Folder.Self.Path;
      if Selected <> '' then
        ImportDirEdit.Text := Selected;
    end;
  except
  end;
end;

procedure InitializeWizard;
var
  Label1: TNewStaticText;
begin
  ImportDataPage := CreateCustomPage(wpSelectTasks,
    '导入旧版数据（可选）',
    '留空则跳过导入。仅复制目标位置尚不存在的配置和日志文件；不会导入运行状态、事务、请求标记或通知队列。');

  Label1 := TNewStaticText.Create(ImportDataPage);
  Label1.Parent := ImportDataPage.Surface;
  Label1.Left := 0;
  Label1.Top := 0;
  Label1.Caption := '旧版程序目录（例如旧版本解压后的文件夹）：';

  ImportDirEdit := TNewEdit.Create(ImportDataPage);
  ImportDirEdit.Parent := ImportDataPage.Surface;
  ImportDirEdit.Left := 0;
  ImportDirEdit.Top := Label1.Top + Label1.Height + 8;
  ImportDirEdit.Width := ImportDataPage.SurfaceWidth - 100;
  ImportDirEdit.Text := ExpandConstant('{param:IMPORTFROM|}');

  ImportBrowseButton := TNewButton.Create(ImportDataPage);
  ImportBrowseButton.Parent := ImportDataPage.Surface;
  ImportBrowseButton.Left := ImportDirEdit.Left + ImportDirEdit.Width + 8;
  ImportBrowseButton.Top := ImportDirEdit.Top - 1;
  ImportBrowseButton.Width := 90;
  ImportBrowseButton.Caption := '浏览...';
  ImportBrowseButton.OnClick := @ImportBrowseClick;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  DataRoot: String;
begin
  DataRoot := ExpandConstant('{localappdata}\PowerSavingPlan');
  if FileExists(AddBackslash(DataRoot) + 'state.json') or FileExists(AddBackslash(DataRoot) + 'power-plan-transaction.json') then
  begin
    Result := '检测到 PowerSavingPlan 仍在运行或存在待恢复的电源方案事务。' + #13#10 +
      '请先执行 PowerSavingPlan.exe -Off 停止省电并恢复原方案，再重新运行安装程序。未修改程序文件和用户数据。';
    exit;
  end;
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  Params: String;
  LegacyDir: String;
  DataRoot: String;
  PowerShellExe: String;
  AppDir: String;
begin
  if CurStep <> ssPostInstall then exit;

  AppDir := ExpandConstant('{app}');
  PowerShellExe := ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe');

  Params := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ' +
    QuoteArg(AppDir + '\Install.ps1');
  if WizardIsTaskSelected('desktopicon') then
    Params := Params + ' -DesktopShortcut';
  if (not ExecAsOriginalUser(PowerShellExe, Params, AppDir, SW_HIDE, ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
    SuppressibleMsgBox('快捷方式和协议注册未完成（退出码 ' + IntToStr(ResultCode) + '）。' + #13#10 +
      '可稍后以当前用户身份在程序目录运行 Repair.ps1：' + AppDir, mbError, MB_OK, IDOK);

  LegacyDir := Trim(ImportDirEdit.Text);
  if LegacyDir <> '' then
  begin
    if not DirExists(LegacyDir) then
      SuppressibleMsgBox('所选旧版程序目录不存在：' + LegacyDir, mbError, MB_OK, IDOK)
    else
    begin
      DataRoot := ExpandConstant('{localappdata}\PowerSavingPlan');
      Params := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ' +
        QuoteArg(AppDir + '\ImportLegacyData.ps1') + ' -LegacyRoot ' + QuoteArg(LegacyDir) +
        ' -DataRoot ' + QuoteArg(DataRoot);
      if (not ExecAsOriginalUser(PowerShellExe, Params, AppDir, SW_HIDE, ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
        SuppressibleMsgBox('旧版数据导入未完成（退出码 ' + IntToStr(ResultCode) + '）。' + #13#10 +
          '可稍后手动运行程序目录中的 ImportLegacyData.ps1 重试。', mbError, MB_OK, IDOK);
    end;
  end;
end;

function InitializeUninstall(): Boolean;
var
  DataRoot: String;
begin
  DataRoot := ExpandConstant('{localappdata}\PowerSavingPlan');
  if FileExists(AddBackslash(DataRoot) + 'state.json') or FileExists(AddBackslash(DataRoot) + 'power-plan-transaction.json') then
  begin
    SuppressibleMsgBox('PowerSavingPlan 仍在运行或存在待恢复的电源方案事务。' + #13#10 +
      '请先执行 "PowerSavingPlan.exe -Off" 停止省电并恢复原方案，再重新卸载。未修改程序文件和用户数据。', mbError, MB_OK, IDOK);
    Result := False;
    exit;
  end;
  Result := True;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ResultCode: Integer;
  Params: String;
  DataRoot: String;
  PowerShellExe: String;
  AppDir: String;
begin
  if CurUninstallStep <> usUninstall then exit;

  AppDir := ExpandConstant('{app}');
  DataRoot := ExpandConstant('{localappdata}\PowerSavingPlan');
  PowerShellExe := ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe');
  Params := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ' +
    QuoteArg(AppDir + '\Uninstall.ps1') + ' -DataRoot ' + QuoteArg(DataRoot);
  if (not Exec(PowerShellExe, Params, AppDir, SW_HIDE, ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
    SuppressibleMsgBox('快捷方式和协议清理未完成（退出码 ' + IntToStr(ResultCode) + '）。' + #13#10 +
      '可稍后手动运行剩余程序目录中的 Uninstall.ps1 完成清理。', mbError, MB_OK, IDOK);
end;