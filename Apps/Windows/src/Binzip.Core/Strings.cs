// SPDX-License-Identifier: MIT
// Binzip for Windows - translation lookup and Windows specific strings.

using System.Globalization;
using System.Text.RegularExpressions;

namespace Binzip.Core;

public static partial class Strings
{
    /// <summary>"ko" when the user's language is Korean, otherwise "en". BINZIP_LANG overrides it.</summary>
    public static string Language { get; set; } = DetectLanguage();

    static string DetectLanguage()
    {
        var forced = Environment.GetEnvironmentVariable("BINZIP_LANG");
        if (!string.IsNullOrEmpty(forced)) return forced.StartsWith("ko", StringComparison.OrdinalIgnoreCase) ? "ko" : "en";
        return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ko" ? "ko" : "en";
    }

    public static bool IsKorean => Language == "ko";

    static readonly Regex Placeholder = new(@"%(@|d|\.\df|lld)");

    /// <summary>Translates <paramref name="key"/>, then substitutes %@ / %d / %.0f placeholders with <paramref name="args"/> in order.</summary>
    public static string T(string key, params object[] args)
    {
        string s = key;
        if (IsKorean && (Windows.TryGetValue(key, out var w) || Shared.TryGetValue(key, out w))) s = w;
        foreach (var a in args)
        {
            var m = Placeholder.Match(s);
            if (!m.Success) break;
            string text = a switch
            {
                double d when m.Value.StartsWith("%.") => d.ToString("F" + m.Value[2], CultureInfo.CurrentCulture),
                IFormattable f => f.ToString(null, CultureInfo.CurrentCulture),
                _ => a?.ToString() ?? "",
            };
            s = s[..m.Index] + text + s[(m.Index + m.Length)..];
        }
        return s.Replace("%%", "%");
    }

    static readonly Dictionary<string, string> Windows = new()
    {
        ["Explorer"] = "탐색기",
        ["Explorer context menu"] = "탐색기 메뉴",
        ["Show extracted files in Explorer"] = "압축 푼 파일을 탐색기에서 보기",
        ["Show the archive in Explorer when done"] = "끝나면 압축 파일을 탐색기에서 보기",
        ["Show the files in Explorer when done"] = "끝나면 파일을 탐색기에서 보기",
        ["Add \"Extract with Binzip\" and \"Compress with Binzip\" to the right-click menu of Explorer. On Windows 11 they are under \"Show more options\"."] =
            "탐색기의 오른쪽 클릭 메뉴에 \"Binzip으로 압축 풀기\"와 \"Binzip으로 압축하기\"를 추가합니다. Windows 11에서는 \"추가 옵션 표시\"에 있습니다.",
        ["Binzip is listed under \"Open with\" for every archive type. Choose it as the default app in Windows Settings."] =
            "모든 압축 형식의 \"연결 프로그램\"에 Binzip이 들어 있습니다. Windows 설정에서 기본 앱으로 고르세요.",
        ["Open Default Apps Settings"] = "기본 앱 설정 열기",
        ["Encrypt file names"] = "파일 이름 암호화",
        ["More"] = "더 보기",
        ["Archive manager for Windows"] = "Windows용 압축 프로그램",
        ["Appearance"] = "모양",
        ["Use system setting"] = "시스템 설정 사용",
        ["Light"] = "밝게",
        ["Dark"] = "어둡게",
        ["Theme"] = "테마",
        ["Language"] = "언어",
        ["Restart Binzip to apply the language."] = "언어를 바꾸려면 Binzip을 다시 시작하세요.",
        ["Ignore system files (.DS_Store, __MACOSX, Thumbs.db)"] = "시스템 파일 무시 (.DS_Store, __MACOSX, Thumbs.db)",
        ["Passwords"] = "암호",
        ["Save this password"] = "이 암호 저장",
        ["Saved passwords are tried automatically next time. Manage them in Settings."] = "저장한 암호는 다음부터 자동으로 시도합니다. 설정에서 관리할 수 있습니다.",
        ["Try saved passwords automatically"] = "저장한 암호 자동으로 시도",
        ["When an archive is encrypted, Binzip tries these passwords before asking. They are encrypted for your Windows account."] = "암호가 걸린 압축 파일을 열 때 Binzip이 묻기 전에 이 암호들을 먼저 시도합니다. 암호는 현재 Windows 계정만 읽을 수 있게 암호화해 저장합니다.",
        ["No saved passwords."] = "저장한 암호가 없습니다.",
        ["Show passwords"] = "암호 표시",
        ["Remove All"] = "모두 제거",
        ["Click again to remove all"] = "한 번 더 누르면 모두 제거",
        ["New password"] = "새 암호",
        ["Open with"] = "연결 프로그램",
        ["Copied"] = "복사함",
        ["Refresh"] = "새로 고침",
        ["Select a folder"] = "폴더 선택",
        ["Add Folder…"] = "폴더 추가…",
        ["Remove"] = "제거",
        ["Clear"] = "지우기",
        ["Clear recent list"] = "최근 목록 지우기",
        ["Open in New Window"] = "새 창에서 열기",
        ["Extract Selected…"] = "선택 항목 풀기…",
        ["Properties"] = "속성",
        ["Items"] = "항목",
        ["Folders"] = "폴더",
        ["Created by"] = "만든 프로그램",
        ["Location"] = "위치",
        ["Volume"] = "분할",
        ["Back"] = "뒤로",
        ["Unsupported format"] = "지원하지 않는 형식",
        ["%d item(s)"] = "항목 %d개",
        ["Unknown"] = "알 수 없음",
        ["Keyboard shortcuts"] = "키보드 단축키",
        ["Total"] = "전체",
        ["Speed"] = "속도",
        ["Show details"] = "자세히",
        ["Errors"] = "오류",
        ["Warnings"] = "경고",
        ["Cancel the operation?"] = "작업을 취소할까요?",
        ["Binzip can't modify this archive"] = "Binzip이 이 압축 파일을 수정할 수 없습니다",
        ["Open Folder"] = "폴더 열기",
        ["Open Archive Folder"] = "압축 파일 폴더 열기",
        ["Compression level"] = "압축 레벨",
        ["Level %d"] = "레벨 %d",
        ["Store (no compression)"] = "저장 (압축 안 함)",
        ["Fastest"] = "가장 빠름",
        ["Good"] = "좋음",
        ["Solid archive"] = "솔리드 압축",
        ["Compress all files as one stream for a better ratio"] = "파일을 하나의 흐름으로 압축해 압축률을 높입니다",
        ["Leave empty for no password"] = "비워 두면 암호 없이 압축합니다",
        ["Where"] = "저장 위치",
        ["Save to"] = "저장 위치",
        ["Destination folder"] = "대상 폴더",
        ["Archive's folder (%@)"] = "압축 파일이 있는 폴더 (%@)",
        ["About this app"] = "이 앱에 관하여",
        ["Open source licenses"] = "오픈 소스 라이선스",
        ["Up"] = "위로",
        ["Close Archive (Ctrl+W)"] = "압축 파일 닫기 (Ctrl+W)",
        ["Ctrl"] = "Ctrl",
        ["Extract all to…"] = "모두 다른 폴더에 풀기…",
        ["The archive could not be updated."] = "압축 파일을 수정하지 못했습니다.",
        ["Default extract folder"] = "기본 압축 풀 위치",
        ["Same folder as the archive"] = "압축 파일과 같은 폴더",
        ["Open the archive in Binzip after creating it"] = "만든 뒤 Binzip에서 압축 파일 열기",
        ["Compress each item to its own archive"] = "항목마다 따로 압축",
        ["Compress to 7Z"] = "7Z로 압축",
        ["BZ2 holds a single file. Choose TBZ for folders or several files."] = "BZ2에는 파일 하나만 담을 수 있습니다. 폴더나 여러 파일은 TBZ를 고르세요.",
    };
}
