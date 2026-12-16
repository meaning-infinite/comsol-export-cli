using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml;

namespace ComsolCli
{
    // Only the small, unambiguous subset below is used for ETA. Never execute model text.
    internal sealed class ScanNumbers
    {
        private readonly Dictionary<string, string> values;
        private int budget = 1024;
        private const string Number = @"[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?";
        private static readonly Regex Literal = new Regex(@"^(" + Number + @")(?:\[([a-zA-Z]+)\])?$");

        internal ScanNumbers(Dictionary<string, string> values) { this.values = values; }

        internal static double Parse(string text)
        {
            double value;
            if (!Double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value) ||
                Double.IsNaN(value) || Double.IsInfinity(value)) throw new FormatException();
            return value;
        }

        private bool Condition(string condition, int depth)
        {
            foreach (string part in condition.Split(new[] { "||" }, StringSplitOptions.None))
            {
                Match test = Regex.Match(part, @"^([^<>=]+)(==|<=|>=|<|>)([^<>=]+)$");
                if (!test.Success) throw new FormatException();
                string unit = null;
                double a = Value(test.Groups[1].Value, ref unit, depth + 1);
                double b = Value(test.Groups[3].Value, ref unit, depth + 1);
                switch (test.Groups[2].Value)
                {
                    case "==": if (a == b) return true; break;
                    case "<=": if (a <= b) return true; break;
                    case ">=": if (a >= b) return true; break;
                    case "<": if (a < b) return true; break;
                    case ">": if (a > b) return true; break;
                }
            }
            return false;
        }

        internal double Value(string text, ref string unit, int depth = 0)
        {
            if (depth > 40 || --budget < 0 || text.Length > 4096) throw new FormatException();
            text = text.Trim();
            Match m = Literal.Match(text);
            if (m.Success)
            {
                string u = m.Groups[2].Value;
                if (unit == null) unit = u;
                if (u != unit) throw new FormatException();
                return Parse(m.Groups[1].Value);
            }
            string expr;
            if (values.TryGetValue(text, out expr)) return Value(expr, ref unit, depth + 1);
            if (text.StartsWith("abs(") && text.EndsWith(")"))
                return Math.Abs(Value(text.Substring(4, text.Length - 5), ref unit, depth + 1));
            m = Regex.Match(text, @"^(\w+)\s*-\s*(\d+(?:\.\d+)?)$");
            if (m.Success)
            {
                if (unit == null) unit = "";
                if (unit != "") throw new FormatException();
                return Value(m.Groups[1].Value, ref unit, depth + 1) - Parse(m.Groups[2].Value);
            }
            if (!text.StartsWith("if(") || !text.EndsWith(")")) throw new FormatException();
            int level = 0, first = -1, second = -1;
            for (int i = 3; i < text.Length - 1; i++)
            {
                if (text[i] == '(') level++;
                if (text[i] == ')') level--;
                if (level < 0) throw new FormatException();
                if (level != 0 || text[i] != ',') continue;
                if (first < 0) first = i;
                else if (second < 0) second = i;
                else throw new FormatException();
            }
            if (level != 0 || second < 0) throw new FormatException();
            bool yes = Condition(text.Substring(3, first - 3), depth);
            return Value(yes ? text.Substring(first + 1, second - first - 1)
                : text.Substring(second + 1, text.Length - second - 2), ref unit, depth + 1);
        }
    }

    // One monitor per job. Keep byte offsets, never hold a lock between refreshes.
    public sealed class SweepProgress
    {
        private sealed class Window
        {
            public double First, Step;
            public int Count;
        }
        private readonly List<Window> windows = new List<Window>();
        private readonly string variable;
        private int group, started;
        private long offset;
        private bool active;
        public int Total { get; private set; }
        public int Done { get; private set; }
        public bool Invalid { get; private set; }
        public bool Tracking { get { return !Invalid && (Done > 0 || started > 0 ||
            (active && windows[group].Count == 1)); } }
        public DateTime FirstSolver { get; private set; }
        public DateTime LastCompletion { get; private set; }
        private bool awaitingEnd;

        private static string Property(XmlElement step, string name, string attribute = "value")
        {
            var p = step.SelectSingleNode("propertyValue[@name='p:" + name + "']") as XmlElement;
            return p == null ? "" : p.GetAttribute(attribute);
        }

        private static string[] Columns(string text, string prefix)
        {
            if (!text.StartsWith(prefix) || !text.EndsWith("'")) throw new FormatException();
            return text.Substring(prefix.Length, text.Length - prefix.Length - 1)
                .Split(new[] { "','" }, StringSplitOptions.None);
        }

        // A single numeric list or several explicitly sparse / Cartesian lists.
        private static IEnumerable<Dictionary<string, string>> Cases(XmlElement scan,
            Dictionary<string, string> values)
        {
            if (scan == null) { yield return values; yield break; }
            string fields = Property(scan, "pname", "valueMatrix");
            int n;
            if (!Int32.TryParse(Regex.Match(fields, @"^1\|(\d+),").Groups[1].Value, out n) ||
                n < 1 || n > 16 || Property(scan, "loadFile") == "on") throw new FormatException();
            string[] names = Columns(fields, "1|" + n + ",'");
            string[] units = Columns(Property(scan, "punit", "valueMatrix"), "1|" + n + ",'");
            string[] lists = Columns(Property(scan, "plistarr", "ValueRows"), n + ",'");
            string type = Property(scan, "sweeptype");
            if (names.Length != n || units.Length != n || lists.Length != n ||
                (n > 1 && type != "filled" && type != "sparse")) throw new FormatException();
            bool product = type == "filled";
            var entries = new string[n][];
            int count = 1;
            for (int i = 0; i < n; i++)
            {
                if (!Regex.IsMatch(names[i], @"^[a-zA-Z_]\w*$") || !Regex.IsMatch(units[i], @"^[a-zA-Z]*$"))
                    throw new FormatException();
                entries[i] = Regex.Split(lists[i].Trim(), @"\s+");
                int size = entries[i].Length;
                if (!product && i > 0 && size != count) throw new FormatException();
                count = product ? checked(count * size) : size;
                if (count > 4096) throw new FormatException();
            }
            for (int j = 0; j < count; j++)
            {
                int pos = j;
                for (int i = n - 1; i >= 0; i--)
                {
                    int size = entries[i].Length;
                    string v = entries[i][pos % size];
                    ScanNumbers.Parse(v);
                    values[names[i]] = v + (units[i] == "" ? "" : "[" + units[i] + "]");
                    if (product) pos /= size;
                }
                yield return values;
            }
        }

        public SweepProgress(XmlElement sweep, XmlElement scan, Dictionary<string, string> values)
        {
            variable = sweep.GetAttribute("op") == "Wavelength" ? "lambda0" : "freq";
            string unit = Property(sweep, "punit");
            string[] units = variable == "lambda0" ? new[] { "m", "mm", "um", "nm", "pm" }
                                                  : new[] { "Hz", "kHz", "MHz", "GHz", "THz" };
            int index = Array.IndexOf(units, unit);
            string aux = Property(sweep, "plist_aux", "valueMatrix");
            var range = Regex.Match(Property(sweep, "plist"), @"^\s*range\(([^(),]+),([^(),]+),([^(),]+)\)\s*$");
            if (!range.Success || index < 0 || Property(sweep, "plist_aux") != "" ||
                (aux != "" && aux != "1|0")) throw new FormatException();
            double scale = Math.Pow(1000, variable == "lambda0" ? -index : index);
            foreach (var parameters in Cases(scan, values))
            {
                var numbers = new ScanNumbers(parameters);
                var v = new double[3];
                for (int i = 0; i < 3; i++)
                {
                    string u = null;
                    v[i] = numbers.Value(range.Groups[i + 1].Value, ref u) * scale;
                    if (u != "" && u != unit) throw new FormatException();
                }
                double intervals = (v[2] - v[0]) / v[1];
                if (!(intervals >= 0 && intervals <= 10000000) ||
                    Math.Abs(intervals - Math.Round(intervals)) > 1e-6) throw new FormatException();
                int count = 1 + (int)Math.Round(intervals);
                windows.Add(new Window { First = v[0], Step = v[1], Count = count });
                Total = checked(Total + count);
            }
        }

        // A parameter line starts a point. Only the next point or solver end confirms completion.
        // A one-point stationary solve can omit the parameter line entirely.
        private static readonly Regex Solver = new Regex(@"^<---.*(?:稳态求解器|Stationary Solver)\b", RegexOptions.IgnoreCase);
        private static readonly Regex Point = new Regex(@"^(?:参数|Parameter)\s+(lambda0|freq)\s*=\s*([+\-\d.Ee]+)");
        private static readonly Regex Finish = new Regex(@"^(?:求解时间|Solution time)\s*[:：]");
        private static readonly Regex Start = new Regex(@"^开始于\s+(\d+年\d+月\d+日 \d+:\d+:\d+)");
        private static readonly Regex End = new Regex(@"^结束时间\s*[:：]\s*(\d+年\d+月\d+日 \d+:\d+:\d+)");

        private void Line(string line)
        {
            // A resumed monitor may be minutes into the next point. Only use the
            // end time belonging to this solver, never that of a later setup step.
            if (awaitingEnd)
            {
                DateTime at;
                if (DateTime.TryParseExact(End.Match(line).Groups[1].Value,
                    "yyyy年M月d日 H:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
                    LastCompletion = at;
                if (LastCompletion != DateTime.MinValue || line.StartsWith("<---") || line.StartsWith("----"))
                    awaitingEnd = false;
            }
            if (Solver.IsMatch(line))
            {
                if (active || group >= windows.Count) { Invalid = true; return; }
                active = true;
                started = 0;
            }
            if (!active) return;
            if (group == 0 && started == 0 && FirstSolver == DateTime.MinValue)
            {
                DateTime at;
                if (DateTime.TryParseExact(Start.Match(line).Groups[1].Value,
                    "yyyy年M月d日 H:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out at))
                    FirstSolver = at;
            }
            Window w = windows[group];
            Match m = Point.Match(line);
            if (m.Success)
            {
                double actual;
                try { actual = ScanNumbers.Parse(m.Groups[2].Value.TrimEnd('.')); }
                catch (FormatException) { Invalid = true; return; }
                double expected = w.First + started * w.Step;
                if (m.Groups[1].Value != variable || started >= w.Count ||
                    Math.Abs(actual - expected) > Math.Abs(expected) * 1e-7) { Invalid = true; return; }
                if (started++ > 0) { Done++; LastCompletion = DateTime.MinValue; }
            }
            if (Finish.IsMatch(line))
            {
                if (started != w.Count && !(w.Count == 1 && started == 0)) { Invalid = true; return; }
                Done++;
                LastCompletion = DateTime.MinValue;
                awaitingEnd = true;
                active = false;
                group++;
            }
        }

        public void Read(string path)
        {
            if (Invalid || !File.Exists(path)) return;
            using (var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                long end = file.Length;
                if (end < offset) { Invalid = true; return; }
                if (end == offset) return;
                byte[] bytes = new byte[Math.Min(65536L, end - offset)];
                while (offset < end && !Invalid)
                {
                    file.Position = offset;
                    int size = file.Read(bytes, 0, (int)Math.Min(bytes.Length, end - offset));
                    if (size == 0) return;
                    int last = Array.LastIndexOf(bytes, (byte)10, size - 1, size);
                    if (last < 0)
                    {
                        if (size == 65536) Invalid = true;
                        return; // Retry partial lines (including split UTF-8 characters) next time.
                    }
                    using (var lines = new StringReader(Encoding.UTF8.GetString(bytes, 0, last + 1)))
                    {
                        string line;
                        while (!Invalid && (line = lines.ReadLine()) != null) Line(line.Trim());
                    }
                    offset += last + 1;
                }
            }
        }
    }
}
