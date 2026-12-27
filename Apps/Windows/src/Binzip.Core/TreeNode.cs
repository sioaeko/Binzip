// SPDX-License-Identifier: MIT
// Binzip for Windows - folder tree built from flat archive entries.

using System.Runtime.InteropServices;
using Binzip.Engine;

namespace Binzip.Core;

public sealed partial class TreeNode
{
    /// <summary>Full path inside the archive ("" = root).</summary>
    public string Id { get; }
    public string Name { get; }
    public bool IsDirectory { get; }
    /// <summary>null for implicit folders.</summary>
    public ArchiveEntry? Entry { get; internal set; }
    public TreeNode? Parent { get; private set; }
    public List<TreeNode> Children { get; } = [];
    readonly Dictionary<string, TreeNode> _childIndex = [];

    // aggregated values for folders
    public long TotalSize { get; private set; }
    public long TotalPacked { get; private set; }
    public int FileCount { get; private set; }

    TreeNode(string path, string name, bool isDirectory)
    {
        Id = path;
        Name = name;
        IsDirectory = isDirectory;
    }

    public long Size => IsDirectory ? TotalSize : Math.Max(0, Entry?.Size ?? 0);
    public long Packed => IsDirectory ? TotalPacked : (Entry?.CompressedSize ?? -1);
    public DateTime? Modified => Entry?.Modified;
    public IEnumerable<TreeNode> Folders => Children.Where(c => c.IsDirectory);
    public bool HasFolders => Children.Any(c => c.IsDirectory);
    public bool IsEncrypted => Entry?.IsEncrypted ?? false;

    public string Extension
    {
        get
        {
            int dot = Name.LastIndexOf('.');
            return dot > 0 && dot < Name.Length - 1 ? Name[(dot + 1)..] : "";
        }
    }

    public string Kind
    {
        get
        {
            if (IsDirectory) return Strings.T("Folder");
            var ext = Extension;
            return ext.Length == 0 ? Strings.T("File") : ext.ToUpperInvariant() + " " + Strings.T("File");
        }
    }

    public TreeNode? Child(string name) => _childIndex.GetValueOrDefault(name);

    void Add(TreeNode node)
    {
        node.Parent = this;
        Children.Add(node);
        _childIndex[node.Name] = node;
    }

    /// <summary>All entries at or below this node (used to extract or delete a folder).</summary>
    public List<ArchiveEntry> AllEntries()
    {
        var out_ = new List<ArchiveEntry>();
        Collect(this, out_);
        return out_;

        static void Collect(TreeNode n, List<ArchiveEntry> acc)
        {
            if (n.Entry != null) acc.Add(n.Entry);
            foreach (var c in n.Children) Collect(c, acc);
        }
    }

    public IEnumerable<TreeNode> Descendants()
    {
        foreach (var c in Children)
        {
            yield return c;
            foreach (var d in c.Descendants()) yield return d;
        }
    }

    public TreeNode? Find(string path)
    {
        TreeNode? n = this;
        foreach (var c in path.Split('/', StringSplitOptions.RemoveEmptyEntries)) n = n?.Child(c);
        return n;
    }

    public List<TreeNode> Breadcrumb
    {
        get
        {
            var out_ = new List<TreeNode>();
            for (var n = this; n != null; n = n.Parent) out_.Insert(0, n);
            return out_;
        }
    }

    /// <summary>True when <paramref name="other"/> is this node or below it.</summary>
    public bool Contains(TreeNode other)
    {
        for (var n = other; n != null; n = n.Parent) if (n == this) return true;
        return false;
    }

    public static TreeNode Build(IEnumerable<ArchiveEntry> entries, string rootName)
    {
        var root = new TreeNode("", rootName, true);
        foreach (var e in entries)
        {
            if (e.Path.Length == 0) continue;
            var parts = e.Path.Split('/');
            var node = root;
            for (int i = 0; i < parts.Length; i++)
            {
                bool last = i == parts.Length - 1;
                var existing = node.Child(parts[i]);
                if (existing != null)
                {
                    if (last) existing.Entry = e;
                    node = existing;
                }
                else
                {
                    var child = new TreeNode(string.Join('/', parts, 0, i + 1), parts[i], !last || e.IsDirectory);
                    if (last) child.Entry = e;
                    node.Add(child);
                    node = child;
                }
            }
        }
        root.Aggregate();
        root.SortRecursively();
        return root;
    }

    (long Size, long Packed, int Count) Aggregate()
    {
        if (!IsDirectory) return (Math.Max(0, Entry?.Size ?? 0), Entry?.CompressedSize ?? -1, 1);
        long s = 0, p = 0;
        int n = 0;
        foreach (var c in Children)
        {
            var r = c.Aggregate();
            s += r.Size;
            n += r.Count;
            // packed size of a folder is unknown if any file's packed size is unknown (solid archives)
            p = (p < 0 || (r.Packed < 0 && !(c.IsDirectory && c.Children.Count == 0))) ? -1 : p + r.Packed;
        }
        TotalSize = s;
        TotalPacked = p;
        FileCount = n;
        return (s, p, n);
    }

    void SortRecursively()
    {
        Children.Sort(Compare);
        foreach (var c in Children) if (c.IsDirectory) c.SortRecursively();
    }

    static int Compare(TreeNode a, TreeNode b)
    {
        if (a.IsDirectory != b.IsDirectory) return a.IsDirectory ? -1 : 1;
        return NaturalCompare(a.Name, b.Name);
    }

    /// <summary>Explorer's ordering ("file2" before "file10").</summary>
    public static int NaturalCompare(string a, string b) => StrCmpLogicalW(a, b);

    [LibraryImport("shlwapi.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int StrCmpLogicalW(string a, string b);
}
