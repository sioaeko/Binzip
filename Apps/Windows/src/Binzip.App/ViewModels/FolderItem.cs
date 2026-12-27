// SPDX-License-Identifier: MIT
// Binzip for Windows - items of the folder tree and of the recent archives list.

using Binzip.App.Services;
using Binzip.Core;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.ViewModels;

public sealed class FolderItem(TreeNode node, ImageSource? icon)
{
    public TreeNode Node { get; } = node;
    public string Name => Node.Name;
    public ImageSource? Icon { get; } = icon;
}

public sealed class RecentItem(string path)
{
    public string Path { get; } = path;
    public string Name => System.IO.Path.GetFileName(Path);
    public string Folder => System.IO.Path.GetDirectoryName(Path) ?? "";
    public ImageSource? Icon => ShellIcons.ForPath(Path);
}
