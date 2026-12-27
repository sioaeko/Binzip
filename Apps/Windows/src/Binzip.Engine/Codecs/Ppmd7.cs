// SPDX-License-Identifier: MIT
// BinzipEngine - PPMd variant H model and decoder (Dmitry Shkarin's public-domain algorithm), as
// used by 7z (method 03 04 01) and RAR 3.x text blocks. The model lives in one arena of
// 12-byte units, exactly like the reference design, because the encoder and decoder must make
// identical allocation-driven decisions (model restarts when memory runs out).

using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Binzip.Engine;

/// <summary>Range decoder interface shared by the 7z and RAR flavours.</summary>
internal interface IPpmdRangeDecoder
{
    uint Threshold(uint total);
    void Decode(uint start, uint size);
    uint DecodeBit(uint size0, uint total);
}

/// <summary>7z flavour.</summary>
internal sealed class Ppmd7zRangeDecoder : IPpmdRangeDecoder
{
    uint _range = 0xFFFFFFFF;
    uint _code;
    readonly Func<byte> _input;

    public Ppmd7zRangeDecoder(Func<byte> input)
    {
        _input = input;
        if (input() != 0) throw ArchiveException.Corrupt("PPMd range coder init");
        for (int i = 0; i < 4; i++) _code = (_code << 8) | input();
        if (_code == 0xFFFFFFFF) throw ArchiveException.Corrupt("PPMd range coder init");
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Normalize()
    {
        if (_range < 1u << 24)
        {
            _code = (_code << 8) | _input();
            _range <<= 8;
            if (_range < 1u << 24)
            {
                _code = (_code << 8) | _input();
                _range <<= 8;
            }
        }
    }

    public uint Threshold(uint total)
    {
        _range /= total;
        return _code / _range;
    }

    public void Decode(uint start, uint size)
    {
        unchecked
        {
            _code -= start * _range;
            _range *= size;
        }
        Normalize();
    }

    public uint DecodeBit(uint size0, uint total)
    {
        uint bound = unchecked((_range / total) * size0);
        uint bit;
        if (_code < bound)
        {
            _range = bound;
            bit = 0;
        }
        else
        {
            unchecked
            {
                _code -= bound;
                _range -= bound;
            }
            bit = 1;
        }
        Normalize();
        return bit;
    }
}

/// <summary>RAR 3.x flavour (carry-less range coder with low/code/range).</summary>
internal sealed class PpmdRarRangeDecoder : IPpmdRangeDecoder
{
    uint _range = 0xFFFFFFFF;
    uint _code;
    uint _low;
    readonly Func<byte> _input;

    public PpmdRarRangeDecoder(Func<byte> input)
    {
        _input = input;
        for (int i = 0; i < 4; i++) _code = (_code << 8) | input();
    }

    void Normalize()
    {
        unchecked
        {
            while (true)
            {
                if ((_low ^ (_low + _range)) >= 1u << 24)
                {
                    if (_range >= 1u << 15) break;
                    _range = (0 - _low) & ((1u << 15) - 1);
                }
                _code = (_code << 8) | _input();
                _range <<= 8;
                _low <<= 8;
            }
        }
    }

    public uint Threshold(uint total)
    {
        _range /= total;
        return unchecked(_code - _low) / _range;
    }

    public void Decode(uint start, uint size)
    {
        unchecked
        {
            _low += start * _range;
            _range *= size;
        }
        Normalize();
    }

    public uint DecodeBit(uint size0, uint total)
    {
        // RAR scales the range first and keeps the rounding loss (unlike the 7z coder).
        _range /= total;
        uint bound = unchecked(_range * size0);
        uint bit;
        if (unchecked(_code - _low) < bound)
        {
            _range = bound;
            bit = 0;
        }
        else
        {
            unchecked
            {
                _low += bound;
                _range *= total - size0;
            }
            bit = 1;
        }
        Normalize();
        return bit;
    }
}

internal sealed unsafe class Ppmd7Model : IDisposable
{
    // constants
    const int MaxO = 64;
    const int UnitSize = 12;
    const int IntBits = 7;
    const int PeriodBits = 7;
    const uint BinScale = 1u << (IntBits + PeriodBits);
    const uint MaxFreq = 124;
    const int NumIndexes = 4 + 4 + 4 + 26;
    static readonly uint[] InitBinEsc = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051];
    static readonly byte[] ExpEscape = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2];

    // tables
    readonly byte[] _indx2Units = new byte[NumIndexes];
    readonly byte[] _units2Indx = new byte[128];
    readonly byte[] _ns2Indx = new byte[256];
    readonly byte[] _ns2BSIndx = new byte[256];
    readonly byte[] _hb2Flag = new byte[256];

    // SEE contexts: 25 x 16 plus a dummy (index 400)
    const int DummySee = 25 * 16;
    readonly ushort[] _seeSumm = new ushort[25 * 16 + 1];
    readonly byte[] _seeShift = new byte[25 * 16 + 1];
    readonly byte[] _seeCount = new byte[25 * 16 + 1];
    readonly ushort[] _binSumm = new ushort[128 * 64];

    // arena (offsets are "refs"; 0 means null)
    readonly byte* _base;
    readonly int _size;
    readonly int _alignOffset;
    readonly uint[] _freeList = new uint[NumIndexes];
    int _loUnit, _hiUnit, _text, _unitsStart;
    uint _glueCount;
    bool _disposed;

    // state
    int _minContext, _maxContext, _foundState;
    int _orderFall, _prevSuccess, _maxOrder, _hiBitsFlag;
    uint _initEsc;
    int _runLength, _initRL;

    readonly sbyte[] _charMask = new sbyte[256];
    readonly int[] _ps = new int[256];
    readonly int[] _succStack = new int[MaxO * 2];

    public Ppmd7Model(int memorySize)
    {
        _size = memorySize;
        _alignOffset = 4 - (memorySize & 3);
        long total = (long)_alignOffset + memorySize + UnitSize * 2;
        _base = (byte*)NativeMemory.AllocZeroed((nuint)total);

        int k = 0;
        for (int i = 0; i < NumIndexes; i++)
        {
            int step = i >= 12 ? 4 : (i >> 2) + 1;
            do { _units2Indx[k++] = (byte)i; step--; } while (step > 0);
            _indx2Units[i] = (byte)k;
        }
        _ns2BSIndx[0] = 0 << 1;
        _ns2BSIndx[1] = 1 << 1;
        for (int i = 2; i < 11; i++) _ns2BSIndx[i] = 2 << 1;
        for (int i = 11; i < 256; i++) _ns2BSIndx[i] = 3 << 1;
        for (int i = 0; i < 3; i++) _ns2Indx[i] = (byte)i;
        int m = 3, kk = 1;
        for (int i = 3; i < 256; i++)
        {
            _ns2Indx[i] = (byte)m;
            kk--;
            if (kk == 0) { m++; kk = m - 2; }
        }
        for (int i = 0x40; i < 0x100; i++) _hb2Flag[i] = 8;
    }

    ~Ppmd7Model() => Free();

    public void Dispose()
    {
        Free();
        GC.SuppressFinalize(this);
    }

    void Free()
    {
        if (_disposed) return;
        _disposed = true;
        NativeMemory.Free(_base);
    }

    // MARK: raw memory access

    [MethodImpl(MethodImplOptions.AggressiveInlining)] byte U8(int o) => _base[o];
    [MethodImpl(MethodImplOptions.AggressiveInlining)] void SetU8(int o, byte v) => _base[o] = v;
    [MethodImpl(MethodImplOptions.AggressiveInlining)] ushort U16(int o) => Unsafe.ReadUnaligned<ushort>(_base + o);
    [MethodImpl(MethodImplOptions.AggressiveInlining)] void SetU16(int o, ushort v) => Unsafe.WriteUnaligned(_base + o, v);
    [MethodImpl(MethodImplOptions.AggressiveInlining)] uint U32(int o) => Unsafe.ReadUnaligned<uint>(_base + o);
    [MethodImpl(MethodImplOptions.AggressiveInlining)] void SetU32(int o, uint v) => Unsafe.WriteUnaligned(_base + o, v);

    // context: NumStats(2) SummFreq(2) Stats(4) Suffix(4); OneState overlays SummFreq+Stats
    int NumStats(int c) => U16(c);
    void SetNumStats(int c, int v) => SetU16(c, (ushort)v);
    uint SummFreq(int c) => U16(c + 2);
    void SetSummFreq(int c, uint v) => SetU16(c + 2, (ushort)v);
    int Stats(int c) => (int)U32(c + 4);
    void SetStats(int c, int v) => SetU32(c + 4, (uint)v);
    int Suffix(int c) => (int)U32(c + 8);
    void SetSuffix(int c, int v) => SetU32(c + 8, (uint)v);
    static int OneState(int c) => c + 2;

    // state: Symbol(1) Freq(1) SuccessorLow(2) SuccessorHigh(2)
    byte Sym(int s) => U8(s);
    uint Freq(int s) => U8(s + 1);
    void SetFreq(int s, uint v) => SetU8(s + 1, (byte)v);
    int Successor(int s) => (int)(U16(s + 2) | ((uint)U16(s + 4) << 16));
    void SetSuccessor(int s, int v)
    {
        SetU16(s + 2, (ushort)v);
        SetU16(s + 4, (ushort)(v >> 16));
    }

    struct StateValue
    {
        public byte B0, B1, B2, B3, B4, B5;
    }

    StateValue ReadState(int s) => new() { B0 = U8(s), B1 = U8(s + 1), B2 = U8(s + 2), B3 = U8(s + 3), B4 = U8(s + 4), B5 = U8(s + 5) };

    void WriteState(int s, StateValue v)
    {
        SetU8(s, v.B0); SetU8(s + 1, v.B1); SetU8(s + 2, v.B2);
        SetU8(s + 3, v.B3); SetU8(s + 4, v.B4); SetU8(s + 5, v.B5);
    }

    void CopyState(int dst, int src) => Buffer.MemoryCopy(_base + src, _base + dst, 6, 6);

    void SwapStates(int a, int b)
    {
        var t = ReadState(a);
        CopyState(a, b);
        WriteState(b, t);
    }

    // MARK: allocator

    int I2U(int i) => _indx2Units[i];
    int U2I(int nu) => _units2Indx[nu - 1];
    static int U2B(int nu) => nu * UnitSize;

    void InsertNode(int node, int indx)
    {
        SetU32(node, _freeList[indx]);
        _freeList[indx] = (uint)node;
    }

    int RemoveNode(int indx)
    {
        int node = (int)_freeList[indx];
        _freeList[indx] = U32(node);
        return node;
    }

    void SplitBlock(int ptr, int oldIndx, int newIndx)
    {
        int nu = I2U(oldIndx) - I2U(newIndx);
        int p = ptr + U2B(I2U(newIndx));
        int i = U2I(nu);
        if (I2U(i) != nu)
        {
            i--;
            int k = I2U(i);
            InsertNode(p + U2B(k), nu - k - 1);
        }
        InsertNode(p, i);
    }

    // node: Stamp(2) NU(2) Next(4) Prev(4)
    void GlueFreeBlocks()
    {
        int head = _alignOffset + _size;
        int n = head;
        _glueCount = 255;

        for (int i = 0; i < NumIndexes; i++)
        {
            var nu = (ushort)I2U(i);
            int next = (int)_freeList[i];
            _freeList[i] = 0;
            while (next != 0)
            {
                int node = next;
                SetU32(node + 4, (uint)n);   // node.Next = n
                SetU32(n + 8, (uint)next);   // NODE(n).Prev = next
                n = next;
                next = (int)U32(node);
                SetU16(node, 0);             // Stamp
                SetU16(node + 2, nu);        // NU
            }
        }
        SetU16(head, 1);
        SetU32(head + 4, (uint)n);
        SetU32(n + 8, (uint)head);
        if (_loUnit != _hiUnit) SetU16(_loUnit, 1);

        // glue adjacent free blocks
        while (n != head)
        {
            int node = n;
            uint nu = U16(node + 2);
            while (true)
            {
                int node2 = node + (int)nu * UnitSize;
                nu += U16(node2 + 2);
                if (U16(node2) != 0 || nu >= 0x10000) break;
                int prev2 = (int)U32(node2 + 8), next2 = (int)U32(node2 + 4);
                SetU32(prev2 + 4, (uint)next2);
                SetU32(next2 + 8, (uint)prev2);
                SetU16(node + 2, (ushort)nu);
            }
            n = (int)U32(node + 4);
        }

        // refill the free lists
        n = (int)U32(head + 4);
        while (n != head)
        {
            int node = n;
            int next = (int)U32(node + 4);
            int nu = U16(node + 2);
            while (nu > 128)
            {
                InsertNode(node, NumIndexes - 1);
                nu -= 128;
                node += 128 * UnitSize;
            }
            int i = U2I(nu);
            if (I2U(i) != nu)
            {
                i--;
                int k = I2U(i);
                InsertNode(node + k * UnitSize, nu - k - 1);
            }
            InsertNode(node, i);
            n = next;
        }
    }

    int AllocUnitsRare(int indx)
    {
        if (_glueCount == 0)
        {
            GlueFreeBlocks();
            if (_freeList[indx] != 0) return RemoveNode(indx);
        }
        int i = indx;
        do
        {
            i++;
            if (i == NumIndexes)
            {
                int numBytes = U2B(I2U(indx));
                _glueCount--;
                if (_unitsStart - _text > numBytes)
                {
                    _unitsStart -= numBytes;
                    return _unitsStart;
                }
                return 0;
            }
        } while (_freeList[i] == 0);
        int r = RemoveNode(i);
        SplitBlock(r, i, indx);
        return r;
    }

    int AllocUnits(int indx)
    {
        if (_freeList[indx] != 0) return RemoveNode(indx);
        int numBytes = U2B(I2U(indx));
        if (numBytes <= _hiUnit - _loUnit)
        {
            int r = _loUnit;
            _loUnit += numBytes;
            return r;
        }
        return AllocUnitsRare(indx);
    }

    int ShrinkUnits(int oldPtr, int oldNU, int newNU)
    {
        int i0 = U2I(oldNU), i1 = U2I(newNU);
        if (i0 == i1) return oldPtr;
        if (_freeList[i1] != 0)
        {
            int ptr = RemoveNode(i1);
            Buffer.MemoryCopy(_base + oldPtr, _base + ptr, U2B(newNU), U2B(newNU));
            InsertNode(oldPtr, i0);
            return ptr;
        }
        SplitBlock(oldPtr, i0, i1);
        return oldPtr;
    }

    // MARK: model

    public void Initialize(int maxOrder)
    {
        _maxOrder = maxOrder;
        RestartModel();
        _seeShift[DummySee] = PeriodBits;
        _seeSumm[DummySee] = 0;
        _seeCount[DummySee] = 64;
    }

    void RestartModel()
    {
        Array.Clear(_freeList);
        _text = _alignOffset;
        _hiUnit = _text + _size;
        _loUnit = _hiUnit - _size / 8 / UnitSize * 7 * UnitSize;
        _unitsStart = _loUnit;
        _glueCount = 0;

        _orderFall = _maxOrder;
        _initRL = -(_maxOrder < 12 ? _maxOrder : 12) - 1;
        _runLength = _initRL;
        _prevSuccess = 0;

        _hiUnit -= UnitSize;
        _minContext = _hiUnit;
        _maxContext = _hiUnit;
        SetSuffix(_minContext, 0);
        SetNumStats(_minContext, 256);
        SetSummFreq(_minContext, 256 + 1);
        _foundState = _loUnit;
        SetStats(_minContext, _loUnit);
        for (int i = 0; i < 256; i++)
        {
            int s = _loUnit + i * 6;
            SetU8(s, (byte)i);
            SetU8(s + 1, 1);
            SetSuccessor(s, 0);
        }
        _loUnit += U2B(256 / 2);

        for (int i = 0; i < 128; i++)
        {
            for (int k = 0; k < 8; k++)
            {
                var val = (ushort)(BinScale - InitBinEsc[k] / (uint)(i + 2));
                for (int m = 0; m < 64; m += 8) _binSumm[i * 64 + k + m] = val;
            }
        }
        for (int i = 0; i < 25; i++)
        {
            for (int k = 0; k < 16; k++)
            {
                int idx = i * 16 + k;
                _seeShift[idx] = PeriodBits - 4;
                _seeSumm[idx] = (ushort)((5 * i + 10) << _seeShift[idx]);
                _seeCount[idx] = 4;
            }
        }
    }

    int CreateSuccessors(bool skip)
    {
        int c = _minContext;
        int upBranch = Successor(_foundState);
        var ps = _succStack;
        int numPs = 0;
        if (!skip) ps[numPs++] = _foundState;
        byte fsSymbol = Sym(_foundState);

        while (Suffix(c) != 0)
        {
            c = Suffix(c);
            int s;
            if (NumStats(c) != 1)
            {
                s = Stats(c);
                while (Sym(s) != fsSymbol) s += 6;
            }
            else s = OneState(c);
            int succ = Successor(s);
            if (succ != upBranch)
            {
                c = succ;
                if (numPs == 0) return c;
                break;
            }
            ps[numPs++] = s;
        }

        byte upSymbol = U8(upBranch);
        int upSuccessor = upBranch + 1;
        uint upFreq;
        if (NumStats(c) == 1) upFreq = Freq(OneState(c));
        else
        {
            int s = Stats(c);
            while (Sym(s) != upSymbol) s += 6;
            uint cf = Freq(s) - 1;
            uint s0 = SummFreq(c) - (uint)NumStats(c) - cf;
            upFreq = 1 + ((2 * cf <= s0) ? (5 * cf > s0 ? 1u : 0u) : ((2 * cf + 3 * s0 - 1) / (2 * s0)));
        }

        do
        {
            int c1;
            if (_hiUnit != _loUnit)
            {
                _hiUnit -= UnitSize;
                c1 = _hiUnit;
            }
            else if (_freeList[0] != 0) c1 = RemoveNode(0);
            else
            {
                c1 = AllocUnitsRare(0);
                if (c1 == 0) return 0;
            }
            SetNumStats(c1, 1);
            int os = OneState(c1);
            SetU8(os, upSymbol);
            SetU8(os + 1, (byte)upFreq);
            SetSuccessor(os, upSuccessor);
            SetSuffix(c1, c);
            SetSuccessor(ps[--numPs], c1);
            c = c1;
        } while (numPs != 0);
        return c;
    }

    void UpdateModel()
    {
        int fSuccessor = Successor(_foundState);
        byte fsSymbol = Sym(_foundState);
        uint fsFreq = Freq(_foundState);

        if (fsFreq < MaxFreq / 4 && Suffix(_minContext) != 0)
        {
            int c = Suffix(_minContext);
            if (NumStats(c) == 1)
            {
                int s = OneState(c);
                if (Freq(s) < 32) SetFreq(s, Freq(s) + 1);
            }
            else
            {
                int s = Stats(c);
                if (Sym(s) != fsSymbol)
                {
                    do { s += 6; } while (Sym(s) != fsSymbol);
                    if (Freq(s) >= Freq(s - 6))
                    {
                        SwapStates(s, s - 6);
                        s -= 6;
                    }
                }
                if (Freq(s) < MaxFreq - 9)
                {
                    SetFreq(s, Freq(s) + 2);
                    SetSummFreq(c, SummFreq(c) + 2);
                }
            }
        }

        if (_orderFall == 0)
        {
            _minContext = CreateSuccessors(true);
            _maxContext = _minContext;
            if (_minContext == 0)
            {
                RestartModel();
                return;
            }
            SetSuccessor(_foundState, _minContext);
            return;
        }

        SetU8(_text, fsSymbol);
        _text++;
        int succ = _text;
        if (_text >= _unitsStart)
        {
            RestartModel();
            return;
        }

        if (fSuccessor != 0)
        {
            if (fSuccessor <= succ)
            {
                int cs = CreateSuccessors(false);
                if (cs == 0)
                {
                    RestartModel();
                    return;
                }
                fSuccessor = cs;
            }
            _orderFall--;
            if (_orderFall == 0)
            {
                succ = fSuccessor;
                if (_maxContext != _minContext) _text--;
            }
        }
        else
        {
            SetSuccessor(_foundState, succ);
            fSuccessor = _minContext;
        }

        int ns = NumStats(_minContext);
        uint s0 = SummFreq(_minContext) - (uint)ns - (Freq(_foundState) - 1);
        uint foundFreq = Freq(_foundState);

        int cc = _maxContext;
        while (cc != _minContext)
        {
            int ns1 = NumStats(cc);
            if (ns1 != 1)
            {
                if ((ns1 & 1) == 0)
                {
                    int oldNU = ns1 >> 1;
                    int i = U2I(oldNU);
                    if (i != U2I(oldNU + 1))
                    {
                        int ptr = AllocUnits(i + 1);
                        if (ptr == 0)
                        {
                            RestartModel();
                            return;
                        }
                        int oldPtr = Stats(cc);
                        Buffer.MemoryCopy(_base + oldPtr, _base + ptr, U2B(oldNU), U2B(oldNU));
                        InsertNode(oldPtr, i);
                        SetStats(cc, ptr);
                    }
                }
                uint sf = SummFreq(cc);
                sf += (2 * ns1 < ns ? 1u : 0u) + 2 * ((4 * ns1 <= ns ? 1u : 0u) & (sf <= (uint)(8 * ns1) ? 1u : 0u));
                SetSummFreq(cc, sf);
            }
            else
            {
                int s = AllocUnits(0);
                if (s == 0)
                {
                    RestartModel();
                    return;
                }
                CopyState(s, OneState(cc));
                SetStats(cc, s);
                if (Freq(s) < MaxFreq / 4 - 1) SetFreq(s, Freq(s) << 1);
                else SetFreq(s, MaxFreq - 4);
                SetSummFreq(cc, Freq(s) + _initEsc + (ns > 3 ? 1u : 0u));
            }
            uint cf = 2 * foundFreq * (SummFreq(cc) + 6);
            uint sf2 = s0 + SummFreq(cc);
            if (cf < 6 * sf2)
            {
                cf = 1 + (cf > sf2 ? 1u : 0u) + (cf >= 4 * sf2 ? 1u : 0u);
                SetSummFreq(cc, SummFreq(cc) + 3);
            }
            else
            {
                cf = 4 + (cf >= 9 * sf2 ? 1u : 0u) + (cf >= 12 * sf2 ? 1u : 0u) + (cf >= 15 * sf2 ? 1u : 0u);
                SetSummFreq(cc, SummFreq(cc) + cf);
            }
            int st = Stats(cc) + ns1 * 6;
            SetSuccessor(st, succ);
            SetU8(st, fsSymbol);
            SetU8(st + 1, (byte)cf);
            SetNumStats(cc, ns1 + 1);
            cc = Suffix(cc);
        }
        _maxContext = fSuccessor;
        _minContext = fSuccessor;
    }

    void Rescale()
    {
        int st = Stats(_minContext);
        int s = _foundState;
        // move the found state to the front
        var tmp = ReadState(s);
        while (s != st)
        {
            CopyState(s, s - 6);
            s -= 6;
        }
        WriteState(s, tmp);

        uint escFreq = SummFreq(_minContext) - Freq(s);
        SetFreq(s, Freq(s) + 4);
        uint adder = _orderFall != 0 ? 1u : 0u;
        SetFreq(s, (Freq(s) + adder) >> 1);
        uint sumFreq = Freq(s);

        int i = NumStats(_minContext) - 1;
        do
        {
            s += 6;
            escFreq -= Freq(s);
            SetFreq(s, (Freq(s) + adder) >> 1);
            sumFreq += Freq(s);
            if (Freq(s) > Freq(s - 6))
            {
                int s1 = s;
                var t = ReadState(s1);
                do
                {
                    CopyState(s1, s1 - 6);
                    s1 -= 6;
                } while (s1 != st && t.B1 > Freq(s1 - 6));
                WriteState(s1, t);
            }
            i--;
        } while (i > 0);

        if (Freq(s) == 0)
        {
            int ns = NumStats(_minContext);
            i = 0;
            do
            {
                i++;
                s -= 6;
            } while (Freq(s) == 0);
            escFreq += (uint)i;
            SetNumStats(_minContext, ns - i);
            if (NumStats(_minContext) == 1)
            {
                var t = ReadState(st);
                do
                {
                    t.B1 = (byte)(t.B1 - (t.B1 >> 1));
                    escFreq >>= 1;
                } while (escFreq > 1);
                InsertNode(st, U2I((ns + 1) >> 1));
                _foundState = OneState(_minContext);
                WriteState(_foundState, t);
                return;
            }
            int n0 = (ns + 1) >> 1, n1 = (NumStats(_minContext) + 1) >> 1;
            if (n0 != n1) SetStats(_minContext, ShrinkUnits(st, n0, n1));
        }
        SetSummFreq(_minContext, sumFreq + escFreq - (escFreq >> 1));
        _foundState = Stats(_minContext);
    }

    (int See, uint EscFreq) MakeEscFreq(int numMasked)
    {
        int ns = NumStats(_minContext);
        int nonMasked = ns - numMasked;
        if (ns != 256)
        {
            int see = _ns2Indx[nonMasked - 1] * 16
                + (nonMasked < NumStats(Suffix(_minContext)) - ns ? 1 : 0)
                + 2 * (SummFreq(_minContext) < (uint)(11 * ns) ? 1 : 0)
                + 4 * (numMasked > nonMasked ? 1 : 0)
                + _hiBitsFlag;
            uint r = (uint)(_seeSumm[see] >> _seeShift[see]);
            _seeSumm[see] = unchecked((ushort)(_seeSumm[see] - r));
            return (see, r + (r == 0 ? 1u : 0u));
        }
        return (DummySee, 1);
    }

    void SeeUpdate(int see)
    {
        if (_seeShift[see] < PeriodBits)
        {
            _seeCount[see] = unchecked((byte)(_seeCount[see] - 1));
            if (_seeCount[see] == 0)
            {
                _seeSumm[see] = unchecked((ushort)(_seeSumm[see] << 1));
                _seeCount[see] = unchecked((byte)(3 << _seeShift[see]));
                _seeShift[see]++;
            }
        }
    }

    void NextContext()
    {
        int c = Successor(_foundState);
        if (_orderFall == 0 && c > _text)
        {
            _minContext = c;
            _maxContext = c;
        }
        else UpdateModel();
    }

    void Update1()
    {
        int s = _foundState;
        SetFreq(s, Freq(s) + 4);
        SetSummFreq(_minContext, SummFreq(_minContext) + 4);
        if (Freq(s) > Freq(s - 6))
        {
            SwapStates(s, s - 6);
            s -= 6;
            _foundState = s;
            if (Freq(s) > MaxFreq) Rescale();
        }
        NextContext();
    }

    void Update1_0()
    {
        _prevSuccess = 2 * Freq(_foundState) > SummFreq(_minContext) ? 1 : 0;
        _runLength += _prevSuccess;
        SetSummFreq(_minContext, SummFreq(_minContext) + 4);
        SetFreq(_foundState, Freq(_foundState) + 4);
        if (Freq(_foundState) > MaxFreq) Rescale();
        NextContext();
    }

    void UpdateBin()
    {
        uint f = Freq(_foundState);
        SetFreq(_foundState, f + (f < 128 ? 1u : 0u));
        _prevSuccess = 1;
        _runLength++;
        NextContext();
    }

    void Update2()
    {
        SetFreq(_foundState, Freq(_foundState) + 4);
        SetSummFreq(_minContext, SummFreq(_minContext) + 4);
        if (Freq(_foundState) > MaxFreq) Rescale();
        _runLength = _initRL;
        UpdateModel();
    }

    // MARK: decoding

    /// <summary>Returns the next byte, -1 at the end marker, -2 on corrupt data.</summary>
    public int DecodeSymbol(IPpmdRangeDecoder rc)
    {
        if (NumStats(_minContext) != 1)
        {
            int s = Stats(_minContext);
            uint count = rc.Threshold(SummFreq(_minContext));
            uint hiCnt = Freq(s);
            if (count < hiCnt)
            {
                rc.Decode(0, Freq(s));
                _foundState = s;
                int symbol = Sym(s);
                Update1_0();
                return symbol;
            }
            _prevSuccess = 0;
            int i = NumStats(_minContext) - 1;
            do
            {
                s += 6;
                hiCnt += Freq(s);
                if (hiCnt > count)
                {
                    rc.Decode(hiCnt - Freq(s), Freq(s));
                    _foundState = s;
                    int symbol = Sym(s);
                    Update1();
                    return symbol;
                }
                i--;
            } while (i > 0);
            if (count >= SummFreq(_minContext)) return -2;
            _hiBitsFlag = _hb2Flag[Sym(_foundState)];
            rc.Decode(hiCnt, SummFreq(_minContext) - hiCnt);
            Array.Fill(_charMask, (sbyte)-1);
            _charMask[Sym(s)] = 0;
            i = NumStats(_minContext) - 1;
            do
            {
                s -= 6;
                _charMask[Sym(s)] = 0;
                i--;
            } while (i > 0);
        }
        else
        {
            int os = OneState(_minContext);
            _hiBitsFlag = _hb2Flag[Sym(_foundState)];
            int idx = ((int)Freq(os) - 1) * 64 + _prevSuccess + _ns2BSIndx[NumStats(Suffix(_minContext)) - 1]
                + _hiBitsFlag + 2 * _hb2Flag[Sym(os)] + ((_runLength >> 26) & 0x20);
            uint prob = _binSumm[idx];
            if (rc.DecodeBit(prob, BinScale) == 0)
            {
                _binSumm[idx] = (ushort)(prob + (1u << IntBits) - ((prob + 32) >> 7));
                _foundState = os;
                int symbol = Sym(os);
                UpdateBin();
                return symbol;
            }
            uint np = prob - ((prob + 32) >> 7);
            _binSumm[idx] = (ushort)np;
            _initEsc = ExpEscape[np >> 10];
            Array.Fill(_charMask, (sbyte)-1);
            _charMask[Sym(os)] = 0;
            _prevSuccess = 0;
        }

        var ps = _ps;
        while (true)
        {
            int numMasked = NumStats(_minContext);
            do
            {
                _orderFall++;
                if (Suffix(_minContext) == 0) return -1;
                _minContext = Suffix(_minContext);
            } while (NumStats(_minContext) == numMasked);

            uint hiCnt = 0;
            int s = Stats(_minContext);
            int i = 0;
            int num = NumStats(_minContext) - numMasked;
            do
            {
                int k = _charMask[Sym(s)];
                hiCnt += Freq(s) & (uint)k;
                ps[i] = s;
                s += 6;
                i -= k;
            } while (i != num);

            var (see, esc) = MakeEscFreq(numMasked);
            uint freqSum = esc + hiCnt;
            uint count = rc.Threshold(freqSum);
            if (count < hiCnt)
            {
                uint acc = 0;
                int j = 0;
                while (true)
                {
                    acc += Freq(ps[j]);
                    if (acc > count) break;
                    j++;
                }
                s = ps[j];
                rc.Decode(acc - Freq(s), Freq(s));
                SeeUpdate(see);
                _foundState = s;
                int symbol = Sym(s);
                Update2();
                return symbol;
            }
            if (count >= freqSum) return -2;
            rc.Decode(hiCnt, freqSum - hiCnt);
            _seeSumm[see] = unchecked((ushort)(_seeSumm[see] + freqSum));
            do
            {
                i--;
                _charMask[Sym(ps[i])] = 0;
            } while (i != 0);
        }
    }
}

/// <summary>7z PPMd stream: 5 property bytes (order, 32-bit memory size), output size known.</summary>
public sealed class Ppmd7DecodeStream : IReadStream, IDisposable
{
    readonly ByteInput _input;
    readonly Ppmd7Model _model;
    Ppmd7zRangeDecoder? _rc;
    long _remaining;
    readonly int _order;

    public Ppmd7DecodeStream(IReadStream stream, byte[] properties, long outputSize)
    {
        if (properties.Length < 5) throw ArchiveException.Corrupt("PPMd properties");
        _order = properties[0];
        long mem = LE.U32(properties, 1);
        if (_order < 2 || _order > 64 || mem < 1 << 11 || mem > int.MaxValue - 12 * 3)
            throw ArchiveException.Corrupt("PPMd properties");
        _input = new ByteInput(stream);
        _model = new Ppmd7Model((int)mem);
        _remaining = outputSize;
    }

    public int Read(Span<byte> buffer)
    {
        if (_remaining <= 0 || buffer.Length == 0) return 0;
        if (_rc == null)
        {
            var src = _input;
            _rc = new Ppmd7zRangeDecoder(() =>
            {
                try { return src.Byte(); }
                catch (ArchiveException) { return 0; }
            });
            _model.Initialize(_order);
        }
        int n = (int)Math.Min(buffer.Length, _remaining);
        for (int i = 0; i < n; i++)
        {
            int c = _model.DecodeSymbol(_rc);
            if (c < 0) throw ArchiveException.Corrupt("PPMd data");
            buffer[i] = (byte)c;
        }
        _remaining -= n;
        return n;
    }

    public void Dispose() => _model.Dispose();
}
