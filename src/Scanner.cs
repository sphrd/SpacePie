using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

namespace SpacePie
{
    /// <summary>
    /// Parallel directory scanner. Worker threads pull directories from a shared LIFO queue and enumerate
    /// them with FindFirstFileEx (basic info + large fetch); a directory's totals are aggregated as soon as
    /// its last child finishes. Junctions and symbolic links are not followed. Every file goes into the index
    /// with its size on disk (rounded to clusters; compressed, sparse and system-compressed files are asked
    /// for their real allocation; online-only cloud files take no space). Folders under the Windows folder are read with
    /// their NTFS file ids, so a file hard-linked into several of them (WinSxS) counts its size on disk once per scan.
    /// </summary>
    internal sealed unsafe class Scanner
    {
        public long FilesSeen, DirsSeen, BytesSeen;
        /// <summary>Size on disk found so far: what a drive's used space measures (the progress of a whole-drive scan).</summary>
        public long AllocSeen;
        public volatile string Current = "";
        public string RootPath;
        /// <summary>How the last scan was done, for the status line.</summary>
        public string Method = "folder by folder";
        /// <summary>Why the master file table was or was not used (for the command line and diagnostics).</summary>
        public string MftNote = "";
        /// <summary>Full paths of files that were extra hard links (no space counted) in the index this scan replaces
        /// (a subfolder rescan): they stay so. Set before Run; only read during the scan.</summary>
        public HashSet<string> KeepExtra;
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
        public double Elapsed { get { return clock.Elapsed.TotalSeconds; } }

        readonly BlockingCollection<DirNode> queue = new BlockingCollection<DirNode>(new ConcurrentStack<DirNode>());
        /// <summary>NTFS file ids met in this scan (folders under the Windows folder only): a second hard link counts no space.</summary>
        readonly ConcurrentDictionary<long, byte> fileIds = new ConcurrentDictionary<long, byte>();
        volatile bool cancel, finished;
        long cluster = 4096;

        public bool Cancelled { get { return cancel; } }

        public void Cancel() { cancel = true; }

        /// <summary>Scans path. allowMft: read the NTFS master file table when possible (drive root, admin rights).</summary>
        public DirNode Run(string path, bool allowMft)
        {
            RootPath = path;
            if (allowMft)
            {
                var mft = MftScanner.TryScan(path, this);
                if (mft != null) { Method = "read from the master file table"; return mft; }
                if (cancel) return new DirNode { Name = path };
            }
            return Run(path);
        }

        public DirNode Run(string path)
        {
            RootPath = path;
            cluster = Native.ClusterSize(path);
            var root = new DirNode { Name = path };
            queue.Add(root);
            int n = Math.Min(32, Math.Max(8, 2 * Environment.ProcessorCount));
            var threads = new Thread[n];
            for (int i = 0; i < n; i++)
            {
                threads[i] = new Thread(Worker) { IsBackground = true, Name = "scan-" + i };
                threads[i].Start();
            }
            foreach (var t in threads) t.Join();
            if (cancel) AggregateAll(root);
            return root;
        }

        void Worker()
        {
            DirNode node;
            while (!finished && !cancel)
                if (queue.TryTake(out node, 50)) Process(node);
        }

        void Process(DirNode node)
        {
            string path = node.FullPath;
            Current = path;
            List<DirNode> subs = null;
#pragma warning disable 420   // cancel is only polled
            FileRec[] files = ReadFolder(path, node, ref subs, cluster, ref cancel, fileIds, KeepExtra);
#pragma warning restore 420

            node.Children = subs;
            if (files != null)
            {
                node.FileList = files;
                long b = 0, a = 0;
                foreach (var f in files) { b += f.Bytes; a += f.Alloc; }
                node.LocalBytes = b; node.LocalAlloc = a; node.LocalFiles = files.Length;
                Interlocked.Add(ref BytesSeen, b);
                Interlocked.Add(ref AllocSeen, a);
                Interlocked.Add(ref FilesSeen, files.Length);
            }
            Interlocked.Increment(ref DirsSeen);

            if (subs != null && !cancel)
            {
                node.Pending = subs.Count;
                foreach (var s in subs) queue.Add(s);
            }
            else Complete(node);
        }

        static readonly string WindowsDir = GetWindowsDir();

        static string GetWindowsDir()
        {
            try { return (Environment.GetFolderPath(Environment.SpecialFolder.Windows) ?? "").TrimEnd('\\'); }
            catch (Exception) { return ""; }
        }

        /// <summary>True when path is dir itself or inside it (case-insensitive, whole path parts only: C:\WindowsApps is
        /// not inside C:\Windows).</summary>
        internal static bool IsWithin(string path, string dir)
        {
            if (string.IsNullOrEmpty(path) || string.IsNullOrEmpty(dir)) return false;
            string p = path.TrimEnd('\\'), d = dir.TrimEnd('\\');
            if (d.Length == 0 || p.Length < d.Length || !p.StartsWith(d, StringComparison.OrdinalIgnoreCase)) return false;
            return p.Length == d.Length || p[d.Length] == '\\';
        }

        /// <summary>
        /// Lists one folder: its files (returned) and, when subs is not null-guarded, its subfolders as new nodes.
        /// Returns null and marks the node denied when the folder cannot be read. Folders under the Windows folder are
        /// read with their NTFS file ids so a file hard-linked into several of them (WinSxS / System32) counts its space
        /// once per fileIds set, like the master file table reader: further links get Alloc = 0. Files listed in keepExtra
        /// (full paths) count no space either. fileIds null = a set for this folder only.
        /// </summary>
        internal static FileRec[] ReadFolder(string path, DirNode node, ref List<DirNode> subs, long cluster, ref bool cancel,
            ConcurrentDictionary<long, byte> fileIds, HashSet<string> keepExtra)
        {
            if (IsWithin(path, WindowsDir))
            {
                List<DirNode> found = null;
                FileRec[] byId = null;
                try { byId = ReadFolderById(path, node, ref found, cluster, ref cancel, fileIds ?? new ConcurrentDictionary<long, byte>(), keepExtra); }
                catch (Exception) { byId = null; }
                if (byId != null)
                {
                    if (found != null) { if (subs == null) subs = found; else subs.AddRange(found); }
                    return byId;
                }
            }
            var files = new List<FileRec>();
            try
            {
                FindData fd;
                FindData* d = &fd;
                IntPtr h = Native.FindFirst(path, d);
                if (h == Native.InvalidHandle)
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err != 2 && err != 18) { node.Denied = true; return null; }
                    return new FileRec[0];
                }
                try
                {
                    do
                    {
                        char* name = d->FileName;
                        uint attr = d->Attributes;
                        if ((attr & Native.AttrDirectory) != 0)
                        {
                            if (Native.IsDots(name) || (attr & Native.AttrReparsePoint) != 0) continue;
                            if (subs == null) subs = new List<DirNode>();
                            subs.Add(new DirNode { Name = new string(name), Parent = node, Modified = Native.WriteTime(d) });
                        }
                        else
                        {
                            long s = Native.Size(d);
                            var f = new FileRec { Name = new string(name), Bytes = s, Modified = Native.WriteTime(d), Accessed = Native.AccessTime(d), Attr = attr };
                            f.Alloc = IsKept(keepExtra, path, f.Name) ? 0 : Native.Allocated(s, attr, cluster, path, f.Name);
                            files.Add(f);
                        }
                    } while (!cancel && Native.FindNextFileW(h, d));
                }
                finally { Native.FindClose(h); }
            }
            catch (Exception) { node.Denied = true; return null; }
            return files.ToArray();
        }

        static bool IsKept(HashSet<string> keepExtra, string dir, string name)
        {
            return keepExtra != null && keepExtra.Count > 0 && keepExtra.Contains(Native.Join(dir, name));
        }

        [ThreadStatic] static byte[] idBuffer;

        // FILE_ID_BOTH_DIR_INFO (WinBase.h; same layout as FILE_ID_BOTH_DIR_INFORMATION in ntifs.h), byte offsets:
        // 0x00 NextEntryOffset, 0x04 FileIndex, 0x08 CreationTime, 0x10 LastAccessTime, 0x18 LastWriteTime, 0x20 ChangeTime,
        // 0x28 EndOfFile, 0x30 AllocationSize, 0x38 FileAttributes, 0x3C FileNameLength (bytes), 0x40 EaSize,
        // 0x44 ShortNameLength (CCHAR), 0x45 pad, 0x46 ShortName[12] (ends at 0x5E), 2 bytes pad to align the LARGE_INTEGER,
        // 0x60 FileId, 0x68 FileName (not null-terminated). sizeof = 0x70; entries are 8-byte aligned.
        const int OffAccess = 0x10, OffWrite = 0x18, OffEndOfFile = 0x28, OffAttributes = 0x38, OffNameLength = 0x3C, OffFileId = 0x60, OffName = 0x68;
        const int IdBufferSize = 64 * 1024;

        /// <summary>One folder read with GetFileInformationByHandleEx(FileIdBothDirectoryInfo): the same records as
        /// FindFirstFile plus each file's id. Null when the folder cannot be read this way (the caller falls back).</summary>
        static FileRec[] ReadFolderById(string path, DirNode node, ref List<DirNode> subs, long cluster, ref bool cancel,
            ConcurrentDictionary<long, byte> fileIds, HashSet<string> keepExtra)
        {
            IntPtr h = Native.OpenDirectory(path);
            if (h == Native.InvalidHandle || h == IntPtr.Zero) return null;
            var files = new List<FileRec>();
            try
            {
                if (idBuffer == null) idBuffer = new byte[IdBufferSize];
                byte[] buffer = idBuffer;
                fixed (byte* buf = buffer)
                {
                    bool first = true;
                    while (!cancel)
                    {
                        int infoClass = first ? Native.FileIdBothDirectoryRestartInfo : Native.FileIdBothDirectoryInfo;
                        if (!Native.GetFileInformationByHandleEx(h, infoClass, buf, (uint)buffer.Length))
                        {
                            if (!first && Marshal.GetLastWin32Error() == Native.ErrorNoMoreFiles) break;
                            return null;
                        }
                        first = false;
                        int off = 0;
                        while (true)
                        {
                            if (off + OffName > buffer.Length) return null;
                            byte* e = buf + off;
                            uint next = *(uint*)e;
                            int nameLength = (int)(*(uint*)(e + OffNameLength) / 2);
                            if (off + OffName + nameLength * 2 > buffer.Length) return null;
                            char* name = (char*)(e + OffName);
                            uint attr = *(uint*)(e + OffAttributes);
                            long written = *(long*)(e + OffWrite);
                            if ((attr & Native.AttrDirectory) != 0)
                            {
                                bool dots = nameLength > 0 && name[0] == '.' && (nameLength == 1 || (nameLength == 2 && name[1] == '.'));
                                if (nameLength > 0 && !dots && (attr & Native.AttrReparsePoint) == 0)
                                {
                                    if (subs == null) subs = new List<DirNode>();
                                    subs.Add(new DirNode { Name = new string(name, 0, nameLength), Parent = node, Modified = written });
                                }
                            }
                            else if (nameLength > 0)
                            {
                                long s = *(long*)(e + OffEndOfFile);
                                long id = *(long*)(e + OffFileId);
                                var f = new FileRec { Name = new string(name, 0, nameLength), Bytes = s, Modified = written, Accessed = *(long*)(e + OffAccess), Attr = attr };
                                if (IsKept(keepExtra, path, f.Name)) f.Alloc = 0;
                                else if (id != 0 && !fileIds.TryAdd(id, 0)) f.Alloc = 0;   // another link of a file counted already
                                else f.Alloc = Native.Allocated(s, attr, cluster, path, f.Name);
                                files.Add(f);
                            }
                            if (next == 0) break;
                            off += (int)next;
                        }
                    }
                }
            }
            finally { Native.CloseHandle(h); }
            return files.ToArray();
        }

        /// <summary>True for a file that has data but counts no space: a further hard link of a file counted elsewhere
        /// (as the master file table reader and the Windows folder reader leave them). Online-only files are not links.</summary>
        internal static bool IsExtraLink(FileRec f)
        {
            // Tiny files can live inside the file table (no clusters): not links, and never held at 0 when they grow.
            return f.Alloc == 0 && f.Bytes >= 4096 && !f.OnlineOnly;
        }

        /// <summary>Full paths of the extra hard links in dir (and its subfolders), to keep them uncounted when the folder is
        /// read again (by name, as the macOS app does: a folder read on its own cannot tell which link was counted). Null
        /// when there are none. Reads the index: call where the index is changed (the window's thread).</summary>
        internal static HashSet<string> ExtraLinks(DirNode dir, bool subfolders)
        {
            if (dir == null) return null;
            HashSet<string> set = null;
            var stack = new Stack<KeyValuePair<DirNode, string>>();
            stack.Push(new KeyValuePair<DirNode, string>(dir, dir.FullPath));
            while (stack.Count > 0)
            {
                var item = stack.Pop();
                var n = item.Key;
                if (n.FileList != null)
                    foreach (var f in n.FileList)
                        if (IsExtraLink(f))
                        {
                            if (set == null) set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                            set.Add(Native.Join(item.Value, f.Name));
                        }
                if (subfolders && n.Children != null)
                    foreach (var c in n.Children) stack.Push(new KeyValuePair<DirNode, string>(c, Native.Join(item.Value, c.Name)));
            }
            return set;
        }

        void Complete(DirNode node)
        {
            while (true)
            {
                node.Aggregate();
                var p = node.Parent;
                if (p == null) { finished = true; return; }
                if (Interlocked.Decrement(ref p.Pending) != 0) return;
                node = p;
            }
        }

        internal static void AggregateAll(DirNode root)
        {
            var order = new List<DirNode>(root.Descendants());
            for (int i = order.Count - 1; i >= 0; i--) order[i].Aggregate();
        }

        /// <summary>Lists the files (not folders) directly inside a directory, from the index when there is one.</summary>
        public static List<FileEntry> ListFiles(DirNode dir)
        {
            var list = new List<FileEntry>();
            if (dir.FileList != null)
            {
                for (int i = 0; i < dir.FileList.Length; i++) list.Add(FileEntry.From(dir, ref dir.FileList[i]));
                return list;
            }
            return list;
        }

        /// <summary>Reads a folder's own files again (not its subfolders) and updates the index and totals.</summary>
        public static bool RefreshFiles(DirNode dir)
        {
            var files = ReadFiles(dir.FullPath, ExtraLinks(dir, false));
            if (files == null) return false;
            dir.SetFiles(files);
            return true;
        }

        /// <summary>A folder's own files read again (null when it can't be read); keepExtra = its extra hard links before
        /// (ExtraLinks), which stay uncounted. Only reads: safe off the window's thread.</summary>
        public static FileRec[] ReadFiles(string path, HashSet<string> keepExtra)
        {
            List<DirNode> ignore = null;
            bool cancel = false;
            return ReadFolder(path, new DirNode(), ref ignore, Native.ClusterSize(path), ref cancel, null, keepExtra);
        }
    }
}
