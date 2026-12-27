// SPDX-License-Identifier: MIT
// Binzip for Windows - looks up theme resources for an element's actual theme (the app theme
// can be overridden per window from the settings).

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Services;

public static class ThemeResources
{
    static object? Find(ResourceDictionary dict, string themeKey, string key)
    {
        if (dict.ThemeDictionaries.TryGetValue(themeKey, out var td) && td is ResourceDictionary t && t.TryGetValue(key, out var v)) return v;
        foreach (var m in dict.MergedDictionaries)
        {
            var r = Find(m, themeKey, key);
            if (r != null) return r;
        }
        return null;
    }

    public static object? Lookup(FrameworkElement element, string key)
    {
        var theme = element.ActualTheme == ElementTheme.Dark ? "Dark" : "Light";
        var res = Application.Current.Resources;
        return Find(res, theme, key) ?? (theme == "Light" ? Find(res, "Default", key) : null) ?? (res.TryGetValue(key, out var v) ? v : null);
    }

    public static Brush Brush(FrameworkElement element, string key)
        => Lookup(element, key) as Brush ?? new SolidColorBrush(Microsoft.UI.Colors.Gray);

    public static Windows.UI.Color Color(FrameworkElement element, string key)
        => Lookup(element, key) is Windows.UI.Color c ? c : Microsoft.UI.Colors.Gray;
}
