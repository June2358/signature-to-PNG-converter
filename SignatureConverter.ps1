<#
서명 사진에서 배경을 제거하고 검은 서명을 투명 PNG로 저장합니다.
실행.bat과 같은 폴더에 두고 Windows PowerShell 5.1에서 실행합니다.
이미지 처리, 미리보기, 편집 상태, 화면을 이 파일 안의 별도 클래스로 구성합니다.
#>
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$InputFiles
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try {
    $appSource = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Threading.Tasks;

// 이미지 처리
public static class SignatureEngine
{
    private const int MaxRotatedPixels = 26000000;

    public static Bitmap LoadBitmap(string path, int maxDimension)
    {
        if (String.IsNullOrWhiteSpace(path) || !File.Exists(path))
            throw new FileNotFoundException("이미지 파일을 찾을 수 없습니다.", path);

        using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (Image source = Image.FromStream(stream, true, true))
        {
            ApplyExifOrientation(source);

            Size size = FitSize(source, maxDimension);
            Bitmap result = new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb);
            try {
                result.SetResolution(96.0f, 96.0f);
                using (Graphics graphics = Graphics.FromImage(result))
                {
                    graphics.Clear(Color.White);
                    graphics.CompositingMode = CompositingMode.SourceOver;
                    if (source.RawFormat.Guid != ImageFormat.Jpeg.Guid)
                        graphics.CompositingQuality = CompositingQuality.HighQuality;
                    graphics.SmoothingMode = SmoothingMode.HighQuality;
                    DrawResampledImage(graphics, source, size);
                }
                return result;
            } catch { result.Dispose(); throw; }
        }
    }

    private static void ApplyExifOrientation(Image image)
    {
        const int OrientationId = 0x0112;
        try
        {
            if (Array.IndexOf(image.PropertyIdList, OrientationId) < 0)
                return;

            PropertyItem property = image.GetPropertyItem(OrientationId);
            switch (BitConverter.ToUInt16(property.Value, 0))
            {
                case 2: image.RotateFlip(RotateFlipType.RotateNoneFlipX); break;
                case 3: image.RotateFlip(RotateFlipType.Rotate180FlipNone); break;
                case 4: image.RotateFlip(RotateFlipType.Rotate180FlipX); break;
                case 5: image.RotateFlip(RotateFlipType.Rotate90FlipX); break;
                case 6: image.RotateFlip(RotateFlipType.Rotate90FlipNone); break;
                case 7: image.RotateFlip(RotateFlipType.Rotate270FlipX); break;
                case 8: image.RotateFlip(RotateFlipType.Rotate270FlipNone); break;
            }
        }
        catch
        {
            // EXIF 방향 정보가 손상된 사진은 저장된 픽셀 방향으로 처리합니다.
        }
    }

    public static Size FitSize(Image image, int limit) {
        Size size = image.Size;
        double ratio = (double)limit / Math.Max(size.Width, size.Height);
        if (ratio >= 1) return size;
        return new Size(Math.Max(1, (int)Math.Round(size.Width * ratio)),
                        Math.Max(1, (int)Math.Round(size.Height * ratio)));
    }

    // 저장과 동시에 다시 그릴 수 있도록 작은 이미지도 복사합니다.
    internal static Bitmap CopyPreview(Bitmap source, int limit) {
        Size size = FitSize(source, limit);
        if (size == source.Size) return (Bitmap)source.Clone();
        var copy = new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb);
        try {
            using (Graphics g = Graphics.FromImage(copy)) {
                g.CompositingMode = CompositingMode.SourceCopy;
                DrawResampledImage(g, source, size);
            }
            return copy;
        } catch {
            copy.Dispose();
            throw;
        }
    }

    internal static bool HasMinimumCropSize(Rectangle bounds)
    {
        return bounds.Width >= 3 && bounds.Height >= 3;
    }

    public static Bitmap Crop(Bitmap source, Rectangle selection)
    {
        if (source == null) throw new ArgumentNullException("source");
        Rectangle bounds = Rectangle.Intersect(new Rectangle(Point.Empty, source.Size), selection);
        if (!HasMinimumCropSize(bounds))
            throw new ArgumentException("서명 주변을 드래그하여 영역을 선택해 주세요.");
        return source.Clone(bounds, PixelFormat.Format32bppArgb);
    }

    public static Bitmap Process(Bitmap source)
    {
        if (source == null)
            throw new ArgumentNullException("source");

        int width = source.Width;
        int height = source.Height;
        byte[] gray = ReadGrayscale(source);
        byte[] contrast = CalculateLocalContrast(gray, width, height);
        ConvertContrastToAlpha(contrast, gray);

        // 이웃을 읽는 동안 원래 농도는 유지하고 결과는 회색조 배열에 씁니다.
        byte[] alpha = gray;
        Rectangle bounds = FilterAndFindBounds(contrast, alpha, width, height);
        if (bounds.IsEmpty)
            throw new InvalidOperationException("서명을 찾지 못했습니다. 획이 포함되도록 영역을 다시 선택해 주세요.");

        int padding = (int)Math.Round(Math.Max(bounds.Width, bounds.Height) * 0.04);
        padding = Math.Max(12, Math.Min(80, padding));
        bounds.Inflate(padding, padding);
        Rectangle padded = Rectangle.Intersect(bounds, new Rectangle(Point.Empty, source.Size));
        return CreateBlackAlphaBitmap(alpha, width, padded);
    }

    private static byte[] ReadGrayscale(Bitmap bitmap)
    {
        int width = bitmap.Width;
        int height = bitmap.Height;
        byte[] gray = new byte[checked(width * height)];
        Rectangle rectangle = new Rectangle(0, 0, width, height);
        BitmapData data = bitmap.LockBits(rectangle, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte[] row = new byte[checked(width * 4)];
            for (int y = 0; y < height; y++)
            {
                IntPtr rowPointer = IntPtr.Add(data.Scan0, y * data.Stride);
                Marshal.Copy(rowPointer, row, 0, row.Length);
                int rowStart = y * width;
                for (int x = 0; x < width; x++)
                {
                    int offset = x * 4;
                    int blue = row[offset];
                    int green = row[offset + 1];
                    int red = row[offset + 2];
                    int sourceAlpha = row[offset + 3];
                    int luminance = (29 * blue + 150 * green + 77 * red + 128) >> 8;
                    if (sourceAlpha < 255)
                        luminance = (luminance * sourceAlpha + 255 * (255 - sourceAlpha) + 127) / 255;
                    gray[rowStart + x] = (byte)luminance;
                }
            }
        }
        finally
        {
            bitmap.UnlockBits(data);
        }
        return gray;
    }

    private static byte[] CalculateLocalContrast(byte[] gray, int width, int height)
    {
        int radius = Math.Max(12, Math.Min(120, Math.Min(width, height) / 24));
        int[] columns = new int[width];
        byte[] contrast = new byte[gray.Length];

        // 아래쪽과 오른쪽은 구간에 포함하지 않습니다. 이동할 때 들어오고 나가는 값만 합산합니다.
        int top = 0, bottom = 0;
        for (int y = 0; y < height; y++)
        {
            if (top < y - radius)
            {
                int offset = top++ * width;
                for (int x = 0; x < width; x++) columns[x] -= gray[offset + x];
            }
            while (bottom < height && bottom <= y + radius)
            {
                int offset = bottom++ * width;
                for (int x = 0; x < width; x++) columns[x] += gray[offset + x];
            }

            int left = 0, right = 0, sum = 0;
            int row = y * width;
            for (int x = 0; x < width; x++)
            {
                if (left < x - radius) sum -= columns[left++];
                while (right < width && right <= x + radius) sum += columns[right++];
                int area = (bottom - top) * (right - left);
                int mean = (sum + area / 2) / area;
                contrast[row + x] = (byte)Math.Max(0, mean - gray[row + x]);
            }
        }
        return contrast;
    }

    private static int CalculateOtsuThreshold(byte[] contrast)
    {
        long[] histogram = new long[256];
        foreach (byte value in contrast) histogram[value]++;

        long weightedTotal = 0;
        for (int value = 0; value < 256; value++)
            weightedTotal += value * histogram[value];

        long backgroundWeight = 0;
        long backgroundSum = 0;
        double bestVariance = -1.0;
        int bestThreshold = 0;

        for (int threshold = 0; threshold < 255; threshold++)
        {
            backgroundWeight += histogram[threshold];
            if (backgroundWeight == 0)
                continue;

            long foregroundWeight = contrast.Length - backgroundWeight;
            if (foregroundWeight == 0)
                break;

            backgroundSum += threshold * histogram[threshold];
            double backgroundMean = (double)backgroundSum / backgroundWeight;
            double foregroundMean = (double)(weightedTotal - backgroundSum) / foregroundWeight;
            double difference = backgroundMean - foregroundMean;
            double variance = (double)backgroundWeight * foregroundWeight * difference * difference;

            if (variance > bestVariance)
            {
                bestVariance = variance;
                bestThreshold = threshold;
            }
        }
        return bestThreshold;
    }

    private static void ConvertContrastToAlpha(byte[] contrast, byte[] gray)
    {
        int otsu = CalculateOtsuThreshold(contrast);
        int threshold = Math.Max(10, Math.Min(96, otsu)) - 3;
        double low = threshold * 0.45;
        double high = threshold * 2.4 + 10.0;
        byte[] lookup = new byte[256];
        for (int i = 0; i < lookup.Length; i++)
            lookup[i] = SmoothAlpha((i - low) / (high - low));

        // 주변 평균보다 10% 어두운 지점부터 보강하고 20%에서 완전히 불투명해집니다.
        for (int i = 0; i < contrast.Length; i++)
        {
            int difference = contrast[i];
            if (difference == 0) continue;

            byte alpha = lookup[difference];
            int localMean = gray[i] + difference;
            int scaledDifference = 10 * difference;
            if (alpha < 255 && scaledDifference > localMean)
                alpha = Math.Max(alpha, SmoothAlpha((double)scaledDifference / localMean - 1.0));
            contrast[i] = alpha;
        }
    }

    private static byte SmoothAlpha(double t)
    {
        t = Math.Max(0.0, Math.Min(1.0, t));
        return (byte)Math.Round(t * t * (3.0 - 2.0 * t) * 255.0);
    }

    private static bool IsIsolated(byte[] source, int index, int width)
    {
        // 진한 점은 이웃 하나만 있어도 유지하고, 흐린 점은 둘 이상일 때 유지합니다.
        int needed = source[index] < 160 ? 2 : 1;
        for (int dy = -1; dy <= 1; dy++)
        {
            for (int dx = -1; dx <= 1; dx++)
            {
                if (dx == 0 && dy == 0) continue;
                if (source[index + dy * width + dx] < 14) continue;
                if (--needed == 0) return false;
            }
        }
        return true;
    }

    private static Rectangle FilterAndFindBounds(byte[] source, byte[] alpha, int width, int height)
    {
        int minRow = Math.Max(2, width / 1500), minColumn = Math.Max(2, height / 1500);
        int[] columns = new int[width];
        int top = height, bottom = 0;
        for (int y = 0; y < height; y++)
        {
            int rowCount = 0;
            int index = y * width;
            for (int x = 0; x < width; x++, index++)
            {
                byte value = source[index];
                if (value == 0) {
                    alpha[index] = 0;
                    continue;
                }
                // 가장자리에 닿은 획은 유지합니다.
                if (x > 0 && x < width - 1 && y > 0 && y < height - 1
                    && IsIsolated(source, index, width)) value = 0;
                alpha[index] = value;
                if (value < 24) continue;
                rowCount++;
                columns[x]++;
            }
            if (rowCount >= minRow) {
                top = Math.Min(top, y);
                bottom = y + 1;
            }
        }
        if (bottom == 0) return Rectangle.Empty;

        int left = 0, right = width;
        while (left < width && columns[left] < minColumn) left++;
        if (left == width) return Rectangle.Empty;
        while (right > left && columns[right - 1] < minColumn) right--;
        return Rectangle.FromLTRB(left, top, right, bottom);
    }

    private static Bitmap CreateBlackAlphaBitmap(byte[] alpha, int sourceWidth, Rectangle bounds)
    {
        int width = bounds.Width, height = bounds.Height;
        Bitmap bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        try {
            bitmap.SetResolution(96.0f, 96.0f);
            Rectangle rectangle = new Rectangle(0, 0, width, height);
            BitmapData data = bitmap.LockBits(rectangle, ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            try
            {
                byte[] row = new byte[checked(width * 4)];
                for (int y = 0; y < height; y++)
                {
                    int rowStart = (y + bounds.Y) * sourceWidth + bounds.X;
                    for (int x = 0; x < width; x++)
                        row[x * 4 + 3] = alpha[rowStart + x];
                    IntPtr rowPointer = IntPtr.Add(data.Scan0, y * data.Stride);
                    Marshal.Copy(row, 0, rowPointer, row.Length);
                }
            }
            finally
            {
                bitmap.UnlockBits(data);
            }
            return bitmap;
        } catch { bitmap.Dispose(); throw; }
    }

    public static Bitmap Rotate(Bitmap source, double degrees)
    {
        if (source == null) throw new ArgumentNullException("source");
        degrees = ((degrees % 360.0) + 360.0) % 360.0;
        double quarters = Math.Round(degrees / 90.0);
        if (Math.Abs(degrees - quarters * 90.0) < 0.00001)
            return RotateQuarterTurns(source, (int)quarters % 4);

        Size sourceSize = source.Size;
        double rotatedWidth, rotatedHeight;
        GetRotatedSize(sourceSize, degrees, out rotatedWidth, out rotatedHeight);
        int width = (int)Math.Ceiling(rotatedWidth);
        int height = (int)Math.Ceiling(rotatedHeight);
        // 회전 결과의 픽셀 수를 제한해 과도한 메모리 할당을 방지합니다.
        if ((long)width * height > MaxRotatedPixels)
            throw new InvalidOperationException("이미지가 너무 커집니다. 서명 주변을 먼저 자른 뒤 회전해 주세요.");
        Bitmap result = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        try
        {
            result.SetResolution(96, 96);
            using (Graphics g = Graphics.FromImage(result))
            {
                g.Clear(Color.Transparent);
                g.CompositingMode = CompositingMode.SourceCopy;
                g.TranslateTransform(width / 2.0f, height / 2.0f);
                g.RotateTransform((float)degrees);
                g.TranslateTransform(-sourceSize.Width / 2.0f, -sourceSize.Height / 2.0f);
                DrawResampledImage(g, source, sourceSize);
            }
            return result;
        }
        catch { result.Dispose(); throw; }
    }

    private static Bitmap RotateQuarterTurns(Bitmap source, int turns)
    {
        Bitmap exact = (Bitmap)source.Clone();
        try {
            switch (turns)
            {
                case 1: exact.RotateFlip(RotateFlipType.Rotate90FlipNone); break;
                case 2: exact.RotateFlip(RotateFlipType.Rotate180FlipNone); break;
                case 3: exact.RotateFlip(RotateFlipType.Rotate270FlipNone); break;
            }
            return exact;
        } catch { exact.Dispose(); throw; }
    }

    internal static void GetRotatedSize(Size size, double degrees, out double width, out double height)
    {
        double radians = degrees * Math.PI / 180.0;
        double cos = Math.Abs(Math.Cos(radians)), sin = Math.Abs(Math.Sin(radians));
        width = size.Width * cos + size.Height * sin;
        height = size.Width * sin + size.Height * cos;
    }

    private static void DrawResampledImage(Graphics graphics, Image source, Size size)
    {
        using (var attributes = new ImageAttributes())
        {
            graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
            graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            attributes.SetWrapMode(WrapMode.TileFlipXY);
            graphics.DrawImage(source, new Rectangle(Point.Empty, size),
                0, 0, source.Width, source.Height, GraphicsUnit.Pixel, attributes);
        }
    }

    public static void SavePng(Bitmap image, string path)
    {
        if (image == null)
            throw new ArgumentNullException("image");
        WritePng(image, Path.GetFullPath(path));
    }

    internal static Size SaveRotatedPng(Bitmap source, double angle, string outputPath)
    {
        // 0°에서는 문서의 결과를 빌려 쓰고, 새로 만든 회전본만 해제합니다.
        using (Bitmap rotated = angle == 0 ? null : Rotate(source, angle)) {
            Bitmap png = rotated ?? source;
            WritePng(png, outputPath);
            return png.Size;
        }
    }

    private static void WritePng(Bitmap image, string outputPath)
    {
        string directory = Path.GetDirectoryName(outputPath);
        Directory.CreateDirectory(directory);
        // 같은 폴더에 쓰기를 마친 뒤 교체해 기존 결과를 보존합니다.
        string temporaryPath = Path.Combine(directory, ".signature-" + Guid.NewGuid().ToString("N") + ".tmp");
        var stream = new FileStream(temporaryPath, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        try {
            using (stream) {
                image.Save(stream, ImageFormat.Png);
                stream.Flush(true);
            }
            if (File.Exists(outputPath)) File.Replace(temporaryPath, outputPath, null);
            else File.Move(temporaryPath, outputPath);
        }
        catch {
            if (File.Exists(temporaryPath)) File.Delete(temporaryPath);
            throw;
        }
    }
}

// 작업 사진과 추출 결과는 문서가 관리합니다. 미리보기용 복사본은 저장하지 않습니다.
public sealed class SignatureDocument : IDisposable {
    private const int PhotoLimit = 3600, OverviewLimit = 1200;
    public string SourcePath { get; private set; }
    public Bitmap Original { get; private set; }
    public Bitmap Overview { get; private set; }
    public Bitmap Result { get; private set; }
    public Rectangle CropBounds { get; private set; }
    public double Angle { get; private set; }

    // 다른 이름으로 저장에 실패해도 이전 폴더는 다음 저장 대화상자에서 사용합니다.
    public string SavedPath { get; private set; }
    public Size SavedSize { get; private set; }
    public Exception LastSaveError { get; private set; }
    public bool LastSaveSucceeded { get { return SavedPath != null && LastSaveError == null; } }

    public static SignatureDocument Open(string path) {
        var doc = new SignatureDocument { SourcePath = Path.GetFullPath(path) };
        doc.Original = SignatureEngine.LoadBitmap(doc.SourcePath, PhotoLimit);
        try {
            Size size = SignatureEngine.FitSize(doc.Original, OverviewLimit);
            if (size != doc.Original.Size) doc.Overview = new Bitmap(doc.Original, size);
            return doc;
        } catch {
            doc.Dispose();
            throw;
        }
    }

    public async Task<Bitmap> ExtractAsync(Rectangle bounds) {
        // 화면과 작업 스레드가 같은 비트맵을 동시에 읽지 않도록 먼저 복사합니다.
        using (Bitmap input = SignatureEngine.Crop(Original, bounds))
            return await Task.Run(() => SignatureEngine.Process(input));
    }

    public void CommitExtraction(Bitmap result, Rectangle bounds) {
        if (result == null) throw new ArgumentNullException("result");
        // 화면에 연결된 비트맵은 추출 결과와 독립적으로 유지합니다.
        if (result == Original || result == Overview) result = (Bitmap)result.Clone();
        ReplaceExtraction(result, bounds);
    }

    private void ReplaceExtraction(Bitmap result, Rectangle bounds) {
        if (Result != null && Result != result) Result.Dispose();
        Result = result;
        CropBounds = bounds;
        Angle = 0;
        ClearSaveHistory();
    }

    public bool SetAngle(double degrees) {
        double rounded = Math.Round(degrees, 1);
        if (rounded == Angle) return false;
        Angle = rounded;
        ClearSaveHistory();
        return true;
    }

    private void ClearSaveHistory() {
        SavedPath = null;
        SavedSize = Size.Empty;
        LastSaveError = null;
    }

    public void Reset() {
        ReplaceExtraction(null, Rectangle.Empty);
    }

    public async Task SaveAsync(string path) {
        Bitmap result = Result;
        double angle = Angle;
        try {
            if (result == null) throw new InvalidOperationException("먼저 서명을 추출해 주세요.");
            string outputPath = Path.GetFullPath(path);
            if (String.Equals(outputPath, SourcePath, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("원본 사진은 덮어쓸 수 없습니다. 다른 이름으로 저장해 주세요.");
            if (!String.Equals(Path.GetExtension(outputPath), ".png", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("파일 이름의 확장자를 .png로 지정해 주세요.");

            Size size = await Task.Run(() => SignatureEngine.SaveRotatedPng(result, angle, outputPath));

            // 저장 중 편집이 바뀌면 새 편집의 저장 기록을 유지합니다.
            if (result != Result || angle != Angle) return;
            SavedPath = outputPath;
            SavedSize = size;
            LastSaveError = null;
        } catch (Exception error) {
            if (result == Result && angle == Angle) LastSaveError = error;
            throw;
        }
    }

    public void Dispose() {
        Reset();
        if (Original != null) Original.Dispose();
        if (Overview != null) Overview.Dispose();
        Original = Overview = null;
    }
}

// 확대와 이동은 화면에만 적용합니다. 선택 영역은 항상 작업 사진의 픽셀 좌표입니다.
public sealed class CropPreview : Control {
    public const int MaxZoom = 8;
    private const int CornerRadius = 9, PanStep = 32;
    private const double WheelFactor = 1.2;
    private readonly Timer redraw = new Timer { Interval = 120 };
    private Bitmap overview, frame;
    private RectangleF frameBounds;
    private PointF center, anchor;
    private enum Drag { None, Draw, Move, Pan, TopLeft, TopRight, BottomLeft, BottomRight }
    private Drag drag;
    private Point start;
    private Rectangle initial;

    public Bitmap Image { get; private set; }
    public Rectangle Selection { get; private set; }
    public Rectangle SelectedArea {
        get { return Selection.IsEmpty && Image != null ? new Rectangle(Point.Empty, Image.Size) : Selection; }
    }
    public RectangleF DisplayBounds { get; private set; }
    public double Zoom { get; private set; }
    public int ZoomPercent { get { return (int)Math.Round(Zoom * 100); } }
    public bool IsNavigating { get { return redraw.Enabled; } }
    public event Action SelectionChanged = delegate {};
    public event Action<int> ZoomChanged = delegate {};

    public CropPreview() {
        Zoom = 1;
        DoubleBuffered = ResizeRedraw = true;
        TabStop = true;
        Cursor = Cursors.Cross;
        AccessibleName = "자를 사진: 휠로 확대, 왼쪽 드래그로 선택, 오른쪽 드래그로 이동";
        redraw.Tick += delegate {
            redraw.Stop();
            Invalidate();
        };
        Resize += delegate { if (Image != null) UpdateViewport(); };
        MouseWheel += (sender, e) => {
            double steps = e.Delta / (double)SystemInformation.MouseWheelScrollDelta;
            SetZoom(Zoom * Math.Pow(WheelFactor, steps), e.Location);
        };
        MouseMove += (sender, e) => {
            if (Image == null) return;
            if (drag == Drag.None) Cursor = CursorFor(HitTest(e.Location));
            else UpdateDrag(e.Location);
        };
        MouseUp += (sender, e) => {
            if (drag == Drag.None) return;
            UpdateDrag(e.Location);
            Capture = false;
        };
        MouseCaptureChanged += delegate { if (!Capture) EndDrag(); };
        Disposed += delegate {
            redraw.Dispose();
            if (frame != null) frame.Dispose();
            Image = overview = null;
        };
    }

    internal struct ViewState {
        public PointF Center;
        public Rectangle Selection;
        public double Zoom;
    }

    internal ViewState CaptureView() {
        return new ViewState { Center = center, Selection = Selection, Zoom = Zoom };
    }

    // 복원 중에는 실패했던 선택·확대 이벤트를 다시 발생시키지 않습니다.
    internal void RestoreView(SignatureDocument document, ViewState view) {
        BindPhoto(document);
        center = view.Center;
        Selection = view.Selection;
        Zoom = view.Zoom;
        if (Image != null) UpdateViewport();
    }

    private void BindPhoto(SignatureDocument document) {
        redraw.Stop();
        Image = document.Original;
        overview = document.Overview;
        frameBounds = RectangleF.Empty;
        if (Image == null) {
            DisplayBounds = RectangleF.Empty;
            Invalidate();
        }
    }

    public void ShowPhoto(SignatureDocument document) {
        BindPhoto(document);
        ClearSelection();
        FitImage();
    }

    private double ScaleFactor {
        get {
            double fit = Math.Min((double)Width / Image.Width, (double)Height / Image.Height);
            return Math.Max(0.0001, fit * Zoom);
        }
    }

    private RectangleF SelectionOnScreen {
        get {
            float scale = (float)ScaleFactor;
            return new RectangleF(DisplayBounds.X + Selection.X * scale, DisplayBounds.Y + Selection.Y * scale,
                                  Selection.Width * scale, Selection.Height * scale);
        }
    }

    private PointF ClampPixel(double x, double y) {
        return new PointF((float)Math.Max(0, Math.Min(Image.Width, x)), (float)Math.Max(0, Math.Min(Image.Height, y)));
    }

    private PointF ToImage(Point p) {
        double scale = ScaleFactor;
        return ClampPixel((p.X - DisplayBounds.X) / scale, (p.Y - DisplayBounds.Y) / scale);
    }

    public void FitImage() {
        Zoom = 1;
        if (Image == null) return;
        center = new PointF(Image.Width / 2f, Image.Height / 2f);
        UpdateViewport();
        redraw.Stop();
        ZoomChanged(ZoomPercent);
    }

    public void SetZoom(double value, Point cursor) {
        if (Image == null || drag != Drag.None) return;
        value = Math.Max(1, Math.Min(MaxZoom, value));
        if (Zoom == value) return;
        // 확대 전 커서 아래 있던 픽셀을 같은 위치에 둡니다.
        PointF pixel = ToImage(cursor);
        Zoom = value;
        double scale = ScaleFactor;
        center = new PointF((float)(pixel.X - (cursor.X - Width / 2.0) / scale),
                            (float)(pixel.Y - (cursor.Y - Height / 2.0) / scale));
        UpdateViewport();
        ZoomChanged(ZoomPercent);
    }

    private static float ClampCenter(float position, int length, float halfView) {
        if (halfView * 2 >= length) return length / 2f;
        return Math.Max(halfView, Math.Min(length - halfView, position));
    }

    private void UpdateViewport() {
        double scale = ScaleFactor;
        center.X = ClampCenter(center.X, Image.Width, (float)(Width / (2 * scale)));
        center.Y = ClampCenter(center.Y, Image.Height, (float)(Height / (2 * scale)));
        DisplayBounds = new RectangleF((float)(Width / 2.0 - center.X * scale), (float)(Height / 2.0 - center.Y * scale),
                                       (float)(Image.Width * scale), (float)(Image.Height * scale));
        redraw.Stop();
        if (overview != null && !frameBounds.IsEmpty && frameBounds != DisplayBounds) redraw.Start();
        Invalidate();
    }

    public void ClearSelection() {
        if (Capture) Capture = false;
        else EndDrag();
        SelectArea(Rectangle.Empty);
    }

    private void EndDrag() {
        drag = Drag.None;
        Cursor = Cursors.Cross;
    }

    private void SelectArea(Rectangle bounds) {
        if (Selection == bounds) return;
        Selection = bounds;
        Invalidate();
        SelectionChanged();
    }

    private Drag HitTest(Point p) {
        if (Selection.IsEmpty) return Drag.Draw;
        RectangleF box = SelectionOnScreen;
        bool left = p.X < box.X + box.Width / 2, top = p.Y < box.Y + box.Height / 2;
        // 작은 사각형에서도 중앙을 잡아 이동할 수 있게 모서리 범위를 제한합니다.
        if (Math.Abs(p.X - (left ? box.Left : box.Right)) <= Math.Min(CornerRadius, box.Width / 3) &&
            Math.Abs(p.Y - (top ? box.Top : box.Bottom)) <= Math.Min(CornerRadius, box.Height / 3)) {
            if (top) return left ? Drag.TopLeft : Drag.TopRight;
            return left ? Drag.BottomLeft : Drag.BottomRight;
        }
        return box.Contains(p) ? Drag.Move : Drag.Draw;
    }

    private static Cursor CursorFor(Drag mode) {
        if (mode == Drag.Move || mode == Drag.Pan) return Cursors.SizeAll;
        if (mode == Drag.TopLeft || mode == Drag.BottomRight) return Cursors.SizeNWSE;
        if (mode == Drag.TopRight || mode == Drag.BottomLeft) return Cursors.SizeNESW;
        return Cursors.Cross;
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (Image == null || drag != Drag.None) return;
        Drag mode = HitTest(e.Location);
        if (mode == Drag.Draw && !DisplayBounds.Contains(e.Location)) return;
        if (e.Button == MouseButtons.Right || e.Button == MouseButtons.Middle) mode = Drag.Pan;
        else if (e.Button != MouseButtons.Left) return;
        Focus();
        drag = mode;
        start = e.Location;
        initial = Selection;
        Cursor = CursorFor(mode);
        if (mode == Drag.Pan) anchor = center;
        else if (mode == Drag.Draw) anchor = ToImage(start);
        else if (mode != Drag.Move) {
            bool left = mode == Drag.TopLeft || mode == Drag.BottomLeft;
            bool top = mode == Drag.TopLeft || mode == Drag.TopRight;
            anchor = new PointF(left ? initial.Right : initial.Left, top ? initial.Bottom : initial.Top);
        }
        Capture = true;
    }

    private void UpdateDrag(Point p) {
        if (drag == Drag.Draw) {
            SelectTo(ToImage(p));
            return;
        }
        double scale = ScaleFactor;
        double dx = (p.X - start.X) / scale, dy = (p.Y - start.Y) / scale;
        if (drag == Drag.Pan) {
            center = new PointF(anchor.X - (float)dx, anchor.Y - (float)dy);
            UpdateViewport();
        } else if (drag == Drag.Move) {
            int x = Math.Max(0, Math.Min(Image.Width - initial.Width, initial.X + (int)Math.Round(dx)));
            int y = Math.Max(0, Math.Min(Image.Height - initial.Height, initial.Y + (int)Math.Round(dy)));
            SelectArea(new Rectangle(new Point(x, y), initial.Size));
        } else {
            // 반대쪽 꼭짓점을 고정하고 실제 이동한 거리만 더합니다.
            int x = anchor.X == initial.Left ? initial.Right : initial.Left;
            int y = anchor.Y == initial.Top ? initial.Bottom : initial.Top;
            SelectTo(ClampPixel(x + Math.Round(dx), y + Math.Round(dy)));
        }
    }

    private void SelectTo(PointF point) {
        Rectangle bounds = Rectangle.FromLTRB(
            (int)Math.Floor(Math.Min(anchor.X, point.X)), (int)Math.Floor(Math.Min(anchor.Y, point.Y)),
            (int)Math.Ceiling(Math.Max(anchor.X, point.X)), (int)Math.Ceiling(Math.Max(anchor.Y, point.Y)));
        SelectArea(SignatureEngine.HasMinimumCropSize(bounds) ? bounds : initial);
    }

    protected override bool IsInputKey(Keys keyData) {
        Keys key = keyData & Keys.KeyCode;
        return key == Keys.Left || key == Keys.Right || key == Keys.Up || key == Keys.Down || base.IsInputKey(keyData);
    }

    protected override void OnKeyDown(KeyEventArgs e) {
        base.OnKeyDown(e);
        if (Image == null) return;
        float step = (float)(PanStep / ScaleFactor);
        if (e.KeyCode == Keys.Left) center.X -= step;
        else if (e.KeyCode == Keys.Right) center.X += step;
        else if (e.KeyCode == Keys.Up) center.Y -= step;
        else if (e.KeyCode == Keys.Down) center.Y += step;
        else return;
        UpdateViewport();
        e.Handled = true;
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        if (Image == null) return;
        RectangleF visible = RectangleF.Intersect(DisplayBounds, ClientRectangle);
        if (visible.IsEmpty) return;
        // 큰 사진을 움직일 때만 축소본을 사용하고 멈추면 고화질로 돌아갑니다.
        if (IsNavigating) {
            e.Graphics.InterpolationMode = InterpolationMode.Bilinear;
            e.Graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            e.Graphics.DrawImage(overview, DisplayBounds);
        } else DrawPhoto(e.Graphics, visible);
        if (!Selection.IsEmpty) DrawSelection(e.Graphics, visible);
    }

    private void DrawPhoto(Graphics output, RectangleF visible) {
        if (frame == null || frame.Size != ClientSize) {
            var replacement = new Bitmap(Width, Height, PixelFormat.Format32bppPArgb);
            if (frame != null) frame.Dispose();
            frame = replacement;
            frameBounds = RectangleF.Empty;
        }
        if (frameBounds != DisplayBounds) {
            float scale = (float)ScaleFactor;
            var source = new RectangleF((visible.X - DisplayBounds.X) / scale, (visible.Y - DisplayBounds.Y) / scale,
                                        visible.Width / scale, visible.Height / scale);
            using (Graphics g = Graphics.FromImage(frame)) {
                g.Clear(BackColor);
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.DrawImage(Image, visible, source, GraphicsUnit.Pixel);
            }
            frameBounds = DisplayBounds;
        }
        output.DrawImageUnscaled(frame, 0, 0);
    }

    private void DrawSelection(Graphics g, RectangleF visible) {
        RectangleF box = SelectionOnScreen;
        using (var outside = new Region(visible))
        using (var shade = new SolidBrush(Color.FromArgb(100, 0, 0, 0)))
        using (var border = new Pen(Color.FromArgb(18, 121, 99), 2)) {
            outside.Exclude(box);
            g.FillRegion(shade, outside);
            g.DrawRectangle(border, box.X, box.Y, box.Width, box.Height);
            DrawHandle(g, border, box.Left, box.Top);
            DrawHandle(g, border, box.Left, box.Bottom);
            DrawHandle(g, border, box.Right, box.Top);
            DrawHandle(g, border, box.Right, box.Bottom);
        }
    }

    private static void DrawHandle(Graphics g, Pen border, float x, float y) {
        g.FillRectangle(Brushes.White, x - 4, y - 4, 8, 8);
        g.DrawRectangle(border, x - 4, y - 4, 8, 8);
    }
}

// 화면에서는 그리기 좌표만 돌립니다. 실제 회전은 PNG를 저장할 때 한 번만 합니다.
public sealed class RotationPreview : Control {
    private const int PreviewLimit = 1000, MarginPixels = 12, GuideSpacing = 48;
    private readonly Bitmap checker = new Bitmap(32, 32);
    private Bitmap preview;
    public double Angle { get; private set; }
    public bool Guides { get; private set; }
    public bool WhiteBackground { get { return BackgroundImage == null; } }

    public RotationPreview() {
        DoubleBuffered = ResizeRedraw = true;
        BackColor = Color.White;
        AccessibleName = "투명 PNG 미리보기";
        TabStop = false;
        using (Graphics g = Graphics.FromImage(checker))
        using (var shade = new SolidBrush(Color.FromArgb(237, 241, 240))) {
            g.Clear(Color.White);
            g.FillRectangle(shade, 0, 0, 16, 16);
            g.FillRectangle(shade, 16, 16, 16, 16);
        }
        BackgroundImageLayout = ImageLayout.Tile;
        BackgroundImage = checker;
        Disposed += delegate {
            if (preview != null) preview.Dispose();
            checker.Dispose();
        };
    }

    public void SetView(double angle, bool guides, bool white) {
        Bitmap background = white ? null : checker;
        if (Angle == angle && Guides == guides && BackgroundImage == background) return;
        Angle = angle;
        Guides = guides;
        BackgroundImage = background;
        Invalidate();
    }

    public void SetPreviewImage(Bitmap source) {
        if (source == null && preview == null) return;
        var next = source == null ? null : SignatureEngine.CopyPreview(source, PreviewLimit);
        Bitmap old = preview;
        preview = next;
        try { Invalidate(); }
        catch {
            preview = old;
            if (next != null) next.Dispose();
            throw;
        }
        if (old != null) old.Dispose();
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        Graphics g = e.Graphics;
        if (Guides) {
            using (var pen = new Pen(Color.FromArgb(100, 90, 135, 185)))
                for (int y = Height / 2 % GuideSpacing; y < Height; y += GuideSpacing)
                    g.DrawLine(pen, 0, y, Width, y);
        }
        if (preview == null || Width <= 2 * MarginPixels || Height <= 2 * MarginPixels) return;

        Size size = preview.Size;
        double width, height;
        SignatureEngine.GetRotatedSize(size, Angle, out width, out height);
        float scale = (float)Math.Min((Width - 2 * MarginPixels) / width, (Height - 2 * MarginPixels) / height);
        GraphicsState state = g.Save();
        try {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.TranslateTransform(Width / 2f, Height / 2f);
            g.RotateTransform((float)Angle);
            g.ScaleTransform(scale, scale);
            g.TranslateTransform(-size.Width / 2f, -size.Height / 2f);
            g.DrawImage(preview, new Rectangle(Point.Empty, size), 0, 0, size.Width, size.Height, GraphicsUnit.Pixel);
        } finally { g.Restore(state); }
    }
}

// 공통 컨트롤과 모양. 공유 글꼴과 도움말은 폼이 닫힐 때 함께 해제합니다.
internal sealed class EditorControls : IDisposable {
    internal static readonly Color Ink = Color.FromArgb(27, 46, 55), Muted = Color.FromArgb(76, 96, 106);
    internal static readonly Color Green = Color.FromArgb(23, 100, 86), Soft = Color.FromArgb(228, 238, 235);
    internal readonly Font BodyFont = new Font("Malgun Gothic", 10);
    private readonly Font buttonFont = new Font("Malgun Gothic", 10, FontStyle.Bold);
    internal readonly Font TitleFont = new Font("Malgun Gothic", 17, FontStyle.Bold);
    internal readonly ToolTip Tips = new ToolTip();

    internal static Panel Spacer() { return new Panel { Width = 8, Dock = DockStyle.Right }; }

    internal static Label MessageLabel(string name) {
        return new Label { Name = name, Dock = DockStyle.Fill, ForeColor = Muted, AutoEllipsis = true,
                           TextAlign = ContentAlignment.MiddleLeft, UseMnemonic = false };
    }

    internal static TrackBar Slider(string name, string caption, int width) {
        return new TrackBar { Name = name, AccessibleName = caption, TickStyle = TickStyle.None, AutoSize = false,
            BackColor = Color.White, Size = new Size(width, 30), Margin = new Padding(0, 6, 8, 0), LargeChange = 100 };
    }

    internal static CheckBox Option(string name, string caption) {
        return new CheckBox { Name = name, Text = caption, Size = new Size(82, 36), Margin = Padding.Empty, Cursor = Cursors.Hand };
    }

    internal Button ButtonFor(string name, string caption, int width, EventHandler click,
                             DockStyle dock = DockStyle.None, bool primary = false) {
        var button = new Button {
            Name = name, Text = caption, Width = width, Height = 36, Font = buttonFont, Cursor = Cursors.Hand,
            Dock = dock, Margin = new Padding(0, 0, 6, 0), FlatStyle = FlatStyle.Flat, UseMnemonic = false,
            BackColor = primary ? Green : Soft, ForeColor = primary ? Color.White : Ink
        };
        button.FlatAppearance.BorderSize = 0;
        button.FlatAppearance.MouseOverBackColor = primary ? Color.FromArgb(15, 80, 69) : Color.FromArgb(211, 229, 224);
        button.Click += click;
        return button;
    }

    internal static void LayoutPage(Panel page, Control canvas, Control[] tools, Control[] options) {
        page.Dock = DockStyle.Fill;
        var bar = new Panel { Dock = DockStyle.Top, Height = 58, Padding = new Padding(12, 10, 10, 8) };
        var left = new FlowLayoutPanel { Dock = DockStyle.Fill, WrapContents = false };
        var right = new FlowLayoutPanel { Dock = DockStyle.Right, AutoSize = true, WrapContents = false };
        left.Controls.AddRange(tools);
        right.Controls.AddRange(options);
        bar.Controls.AddRange(new[] { left, right });
        canvas.Dock = DockStyle.Fill;
        page.Controls.Add(canvas);
        page.Controls.Add(bar);
    }

    internal static string SizeText(Size size) { return size.Width + " × " + size.Height + " px"; }

    public void Dispose() {
        Tips.Dispose();
        buttonFont.Dispose();
        TitleFont.Dispose();
        BodyFont.Dispose();
    }
}

internal sealed class LandingPage : TableLayoutPanel {
    internal readonly Button StartButton;

    internal LandingPage(EditorControls ui, EventHandler choosePhoto) {
        Name = "landing";
        Dock = DockStyle.Fill;
        Cursor = Cursors.Hand;
        ColumnCount = 1;
        RowCount = 6;
        RowStyles.Add(new RowStyle(SizeType.Percent, 50));
        foreach (int height in new[] { 76, 48, 36, 80 })
            RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        RowStyles.Add(new RowStyle(SizeType.Percent, 50));
        var icon = new Panel { Anchor = AnchorStyles.None, Size = new Size(80, 68) };
        icon.Paint += DrawPhotoIcon;
        var intro = new Label { AutoSize = true, Font = ui.TitleFont, Text = "서명 사진을 여기에 놓으세요", Anchor = AnchorStyles.None };
        var formats = new Label { AutoSize = true, ForeColor = EditorControls.Muted, Text = "JPG  ·  PNG  ·  BMP  ·  GIF  ·  TIFF", Anchor = AnchorStyles.None };
        foreach (Control target in new Control[] { this, icon, intro, formats }) target.Click += choosePhoto;
        StartButton = ui.ButtonFor("startButton", "사진 열기", 180, choosePhoto, primary: true);
        StartButton.Anchor = AnchorStyles.None;
        StartButton.Height = 46;
        StartButton.Margin = Padding.Empty;
        ui.Tips.SetToolTip(StartButton, "Ctrl+O");
        Controls.Add(icon, 0, 1);
        Controls.Add(intro, 0, 2);
        Controls.Add(formats, 0, 3);
        Controls.Add(StartButton, 0, 4);
    }

    private static void DrawPhotoIcon(object sender, PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var pen = new Pen(EditorControls.Green, 3) { LineJoin = LineJoin.Round }) {
            g.DrawRectangle(pen, 12, 12, 55, 43);
            g.DrawEllipse(pen, 23, 21, 8, 8);
            g.DrawLines(pen, new[] { new Point(13, 49), new Point(31, 35), new Point(40, 42), new Point(54, 27), new Point(66, 40) });
        }
    }
}

internal sealed class CropPage : Panel {
    internal readonly CropPreview Canvas = new CropPreview { Name = "crop", BackColor = Color.FromArgb(217, 227, 225) };
    private readonly Label area = new Label {
        Name = "area", Size = new Size(182, 36), TextAlign = ContentAlignment.MiddleRight,
        ForeColor = EditorControls.Muted, Margin = new Padding(0, 0, 12, 0)
    };
    private readonly TrackBar zoom = EditorControls.Slider("zoomSlider", "화면 확대 배율", 172);
    private readonly Label zoomLabel = new Label { Name = "zoomLabel", Size = new Size(104, 36), TextAlign = ContentAlignment.MiddleLeft };
    private readonly Button clearButton;

    internal CropPage(EditorControls ui) {
        zoom.SetRange(100, CropPreview.MaxZoom * 100);
        zoom.SmallChange = 25;
        zoom.ValueChanged += delegate {
            if (zoom.Value != Canvas.ZoomPercent) Canvas.SetZoom(zoom.Value / 100.0, new Point(Canvas.Width / 2, Canvas.Height / 2));
        };
        Canvas.ZoomChanged += ShowZoom;
        var fit = ui.ButtonFor("fitButton", "화면 맞춤", 100, delegate { Canvas.FitImage(); });
        clearButton = ui.ButtonFor("clearButton", "선택 해제", 102, delegate { Canvas.ClearSelection(); });
        ui.Tips.SetToolTip(clearButton, "Esc");
        EditorControls.LayoutPage(this, Canvas, new Control[] { zoomLabel, zoom, fit }, new Control[] { area, clearButton });
    }

    internal void ShowZoom(int percent) {
        zoom.Value = percent;
        zoomLabel.Text = "확대  " + percent + "%";
    }

    internal void ShowSelection(Rectangle selection) {
        clearButton.Enabled = !selection.IsEmpty;
        area.Text = selection.IsEmpty ? "사진 전체" : EditorControls.SizeText(selection.Size);
    }
}

internal sealed class RotationPage : Panel {
    private const int StepsPerDegree = 10;
    internal readonly RotationPreview Canvas = new RotationPreview { Name = "preview" };
    private readonly NumericUpDown angleInput = new NumericUpDown {
        Name = "angleInput", AccessibleName = "회전 각도 (도)", Minimum = -180, Maximum = 180,
        DecimalPlaces = 1, Increment = 1m / StepsPerDegree, Width = 82, Margin = new Padding(0, 5, 2, 0)
    };
    private readonly TrackBar angleSlider = EditorControls.Slider("angleSlider", "회전 각도", 148);
    private readonly CheckBox guides = EditorControls.Option("guidesCheck", "수평선"), white = EditorControls.Option("whiteCheck", "흰 배경");

    internal double InputAngle { get { return (double)angleInput.Value; } }

    internal RotationPage(EditorControls ui, Func<double> currentAngle, Action<double> applyAngle, Action<int> rotateBy) {
        var label = new Label { Text = "회전 (°)", Size = new Size(62, 36), TextAlign = ContentAlignment.MiddleLeft };
        angleSlider.SetRange(-180 * StepsPerDegree, 180 * StepsPerDegree);
        ui.Tips.SetToolTip(angleSlider, "방향키로 0.1°씩 조절합니다.");
        angleInput.ValueChanged += delegate { applyAngle(InputAngle); };
        angleSlider.ValueChanged += delegate { applyAngle(angleSlider.Value / (double)StepsPerDegree); };
        EventHandler refresh = delegate { Canvas.SetView(currentAngle(), guides.Checked, white.Checked); };
        guides.CheckedChanged += refresh;
        white.CheckedChanged += refresh;
        var left = ui.ButtonFor("leftButton", "왼쪽 90°", 90, delegate { rotateBy(-90); });
        var right = ui.ButtonFor("rightButton", "오른쪽 90°", 100, delegate { rotateBy(90); });
        var zero = ui.ButtonFor("zeroButton", "0°로 복원", 96, delegate { applyAngle(0); });
        EditorControls.LayoutPage(this, Canvas, new Control[] { label, angleInput, angleSlider, left, right, zero }, new[] { guides, white });
    }

    internal void ShowAngle(double angle) {
        angleInput.Value = (decimal)angle;
        angleSlider.Value = (int)Math.Round(angle * StepsPerDegree);
        Canvas.SetView(angle, guides.Checked, white.Checked);
    }
}

// 폼은 문서 교체, 화면 전환과 비동기 작업 순서를 관리합니다.
public class WorkflowForm : Form {
    private readonly EditorControls ui = new EditorControls();
    private readonly Panel header = new Panel { Dock = DockStyle.Top, Height = 76, Padding = new Padding(0, 18, 0, 18) };
    private readonly Panel workspace = new Panel { Name = "workspace", Dock = DockStyle.Fill, BackColor = Color.White };
    private readonly Label heading = new Label { Name = "heading", Dock = DockStyle.Left, Width = 158, TextAlign = ContentAlignment.MiddleLeft };
    private readonly Label filename = EditorControls.MessageLabel("filename"), status = EditorControls.MessageLabel("status");
    private readonly LandingPage landing;
    private readonly CropPage cropPage;
    private readonly RotationPage previewPage;
    private Control currentPage;
    private Button openButton, resetButton, backButton, folderButton, primaryButton;

    public SignatureDocument Document { get; private set; }
    public bool IsBusy { get; private set; }
    public bool ClosePending { get; private set; }

    public WorkflowForm(string[] initialFiles) {
        Document = new SignatureDocument();
        Text = "서명 변환기";
        Font = ui.BodyFont;
        ForeColor = EditorControls.Ink;
        BackColor = Color.FromArgb(243, 247, 246);
        AutoScaleMode = AutoScaleMode.Dpi;
        StartPosition = FormStartPosition.CenterScreen;
        MinimumSize = new Size(860, 510);
        Size room = Screen.FromPoint(Cursor.Position).WorkingArea.Size;
        ClientSize = new Size(Math.Min(980, room.Width - 48), Math.Min(638, room.Height - 64));
        Padding = new Padding(20, 0, 20, 0);

        SuspendLayout();
        landing = new LandingPage(ui, ChoosePhoto);
        cropPage = new CropPage(ui);
        cropPage.Canvas.SelectionChanged += delegate { if (currentPage == cropPage && !IsBusy) UpdateSelection(); };
        previewPage = new RotationPage(ui, () => Document.Angle, ApplyAngle, RotateBy);
        workspace.Controls.AddRange(new Control[] { cropPage, previewPage, landing });
        BuildWindowBars();
        ShowPage(landing);
        AllowDrop = true;
        ResumeLayout(true);
        Shown += async delegate { await OpenPhotosAsync(initialFiles); };
    }

    private void BuildWindowBars() {
        heading.Font = ui.TitleFont;
        filename.Text = "흰 종이에 쓴 서명을 투명 PNG로 변환합니다.";
        openButton = ui.ButtonFor("openButton", "다른 사진 열기", 134, ChoosePhoto, DockStyle.Right);
        resetButton = ui.ButtonFor("resetButton", "편집 초기화", 112, delegate { ResetEdits(); }, DockStyle.Right);
        ui.Tips.SetToolTip(openButton, "Ctrl+O");
        ui.Tips.SetToolTip(resetButton, "사진은 유지하고 선택 영역과 회전 각도를 지웁니다.");
        header.Controls.AddRange(new Control[] { filename, heading, resetButton, EditorControls.Spacer(), openButton });

        var footer = new Panel { Dock = DockStyle.Bottom, Height = 76, Padding = new Padding(0, 16, 0, 16) };
        backButton = ui.ButtonFor("backButton", "다시 자르기", 118, delegate { ShowPage(cropPage); }, DockStyle.Left);
        folderButton = ui.ButtonFor("folderButton", "저장 폴더 열기", 136, OpenSavedFolder, DockStyle.Right);
        primaryButton = ui.ButtonFor("primaryButton", "미리보기", 184, async delegate {
            if (IsBusy) return;
            if (currentPage == cropPage) await ApplyCropAsync();
            else if (currentPage == previewPage) await SavePhotoAsync();
        }, DockStyle.Right, primary: true);
        footer.Controls.AddRange(new Control[] { status, backButton, folderButton, EditorControls.Spacer(), primaryButton });
        Controls.AddRange(new Control[] { workspace, header, footer });
    }

    private void ShowPage(Control page) {
        // 창을 숨기면 자식 컨트롤의 Visible도 false가 되므로 현재 단계를 별도로 기억합니다.
        currentPage = page;
        bool editing = page != landing;
        bool reviewing = page == previewPage;
        foreach (Control child in workspace.Controls) child.Visible = child == page;
        openButton.Visible = resetButton.Visible = primaryButton.Visible = editing;
        backButton.Visible = reviewing;
        if (!reviewing) folderButton.Visible = false;
        status.Padding = new Padding(reviewing ? 14 : 0, 0, 8, 0);
        AcceptButton = editing ? primaryButton : landing.StartButton;
        ui.Tips.SetToolTip(primaryButton, reviewing ? "Ctrl+S" : "Enter");
        if (reviewing) ShowSaveState();
        else if (editing) {
            heading.Text = "영역 선택";
            UpdateSelection();
        } else {
            heading.Text = Text;
            ShowMessage("사진은 이 PC에서만 처리하며 원본은 바뀌지 않습니다.");
        }
    }

    private void UpdateSelection() {
        Rectangle selection = cropPage.Canvas.Selection;
        bool whole = selection.IsEmpty;
        cropPage.ShowSelection(selection);
        primaryButton.Text = whole ? "전체 사진 미리보기" : "선택 영역 미리보기";
        ShowMessage(whole ? "드래그로 영역 선택   ·   휠로 확대   ·   오른쪽 버튼으로 화면 이동"
                          : "안쪽을 끌어 이동   ·   모서리로 크기 조절   ·   Esc로 선택 해제");
    }

    private void ShowSaveState() {
        Exception error = Document.LastSaveError;
        bool saved = Document.LastSaveSucceeded;
        folderButton.Visible = saved;
        if (error != null) {
            heading.Text = "저장 실패";
            primaryButton.Text = "다시 저장";
            string reason = error is IOException ? "파일을 사용 중인지 확인하거나 다른 이름으로 저장해 주세요." : error.Message;
            ShowMessage("저장하지 못했습니다. " + reason, error);
        } else if (saved) {
            heading.Text = "저장 완료";
            primaryButton.Text = "다른 이름으로 저장";
            ShowMessage(EditorControls.SizeText(Document.SavedSize) + "   ·   " + Path.GetFileName(Document.SavedPath), tip: Document.SavedPath);
        } else {
            heading.Text = "미리보기";
            primaryButton.Text = "투명 PNG 저장";
            ShowMessage("배경과 수평선은 저장되지 않습니다.   Ctrl+S로 저장");
        }
    }

    private void ShowMessage(string text, Exception error = null, string tip = null) {
        status.Text = text;
        status.ForeColor = error == null ? EditorControls.Muted : Color.FromArgb(161, 50, 33);
        if (error != null && !text.Contains(error.Message)) tip = text + "\r\n" + error.Message;
        tip = tip ?? text;
        if (ui.Tips.GetToolTip(status) != tip) ui.Tips.SetToolTip(status, tip);
    }

    protected override void OnDragEnter(DragEventArgs e) {
        base.OnDragEnter(e);
        if (!IsBusy && e.Data.GetDataPresent(DataFormats.FileDrop)) e.Effect = DragDropEffects.Copy;
    }

    protected override async void OnDragDrop(DragEventArgs e) {
        base.OnDragDrop(e);
        if (!IsBusy) await OpenPhotosAsync(e.Data.GetData(DataFormats.FileDrop) as string[]);
    }

    protected override bool ProcessCmdKey(ref Message message, Keys keys) {
        if (keys == (Keys.Control | Keys.O)) {
            if (!IsBusy) (currentPage == landing ? landing.StartButton : openButton).PerformClick();
        } else if (keys == (Keys.Control | Keys.S)) {
            if (!IsBusy && currentPage == previewPage) primaryButton.PerformClick();
        } else if (keys == Keys.Escape && !IsBusy && currentPage == cropPage) {
            cropPage.Canvas.ClearSelection();
        } else return base.ProcessCmdKey(ref message, keys);
        return true;
    }

    protected override void OnFormClosing(FormClosingEventArgs e) {
        base.OnFormClosing(e);
        if (!IsBusy) return;
        ClosePending = e.Cancel = true;
        ShowMessage("작업을 마치면 창이 닫힙니다.");
    }

    private void SetBusy(bool busy) {
        IsBusy = UseWaitCursor = busy;
        header.Enabled = workspace.Enabled = !busy;
        backButton.Enabled = folderButton.Enabled = primaryButton.Enabled = !busy;
    }

    private async Task RunJobAsync(string message, Func<Task> work, Action<Exception> failed) {
        if (IsBusy) return;
        // PowerShell의 기본 컨텍스트가 있어도 화면 갱신은 UI 스레드에서 마칩니다.
        if (!(System.Threading.SynchronizationContext.Current is WindowsFormsSynchronizationContext))
            System.Threading.SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
        try {
            SetBusy(true);
            ShowMessage(message);
            await work();
        }
        catch (Exception error) { failed(error); }
        finally {
            SetBusy(false);
            if (ClosePending) Close();
            else if (Document.Original != null) primaryButton.Select();
        }
    }

    protected virtual DialogResult ShowFileDialog(FileDialog dialog) { return dialog.ShowDialog(this); }

    private async void ChoosePhoto(object sender, EventArgs e) {
        if (IsBusy) return;
        string[] sourcePaths;
        using (var dialog = new OpenFileDialog {
            Title = "서명 사진 열기", Filter = "이미지 파일|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.tif;*.tiff",
            InitialDirectory = Path.GetDirectoryName(Document.SourcePath), RestoreDirectory = true
        }) {
            if (ShowFileDialog(dialog) != DialogResult.OK) return;
            sourcePaths = dialog.FileNames;
        }
        await OpenPhotosAsync(sourcePaths);
    }

    private async Task OpenPhotosAsync(string[] sourcePaths) {
        if (sourcePaths == null || sourcePaths.Length == 0) return;
        await RunJobAsync("사진을 여는 중입니다…", async () => {
            var next = await Task.Run(() => SignatureDocument.Open(sourcePaths[0]));
            ReplacePhoto(next);
            if (sourcePaths.Length > 1) ShowMessage("한 번에 한 장씩 편집합니다. 첫 번째 사진을 불러왔습니다.");
        }, error => {
            string text;
            if (error is FileNotFoundException) text = "파일을 찾을 수 없습니다. 사진 위치를 확인해 주세요.";
            else if (error is UnauthorizedAccessException) text = "파일을 열 권한이 없습니다. 다른 사진을 선택해 주세요.";
            else if (error is InvalidOperationException) text = error.Message;
            else text = "사진을 열지 못했습니다. 파일이 손상되었거나 지원하지 않는 형식일 수 있습니다.";
            ShowMessage(text, error);
        });
    }

    private void ReplacePhoto(SignatureDocument next) {
        var previous = Document;
        var crop = cropPage.Canvas;
        var view = crop.CaptureView();
        Control previousPage = currentPage;
        string caption = filename.Text;
        try {
            Document = next;
            filename.Text = Path.GetFileName(next.SourcePath) + "   ·   작업 크기 " + EditorControls.SizeText(next.Original.Size);
            ui.Tips.SetToolTip(filename, next.SourcePath);
            StartCropping();
        } catch (Exception error) {
            Document = previous;
            try {
                crop.RestoreView(previous, view);
                cropPage.ShowZoom(crop.ZoomPercent);
            } finally { next.Dispose(); }
            previewPage.ShowAngle(Document.Angle);
            ShowPage(previousPage);
            filename.Text = caption;
            ui.Tips.SetToolTip(filename, previous.SourcePath);
            throw new InvalidOperationException("새 사진을 표시하지 못했습니다. 이전 화면을 유지합니다.", error);
        }
        previous.Dispose();
    }

    private void StartCropping() {
        cropPage.Canvas.ShowPhoto(Document);
        previewPage.ShowAngle(Document.Angle);
        ShowPage(cropPage);
        // 화면 전환이 성공할 때까지 이전 미리보기를 보관합니다.
        previewPage.Canvas.SetPreviewImage(null);
    }

    private void ResetEdits() {
        Document.Reset();
        StartCropping();
        ShowMessage("사진을 처음 열었을 때로 돌아왔습니다.");
    }

    private async Task ApplyCropAsync() {
        Rectangle bounds = cropPage.Canvas.SelectedArea;
        if (Document.CropBounds == bounds) {
            ShowPage(previewPage);
            return;
        }
        await RunJobAsync("배경을 지우는 중입니다…", async () => {
            Bitmap result = await Document.ExtractAsync(bounds);
            // 새 미리보기가 준비된 뒤에만 이전 결과를 교체합니다.
            try { previewPage.Canvas.SetPreviewImage(result); }
            catch {
                result.Dispose();
                throw;
            }
            Document.CommitExtraction(result, bounds);
            previewPage.ShowAngle(Document.Angle);
            ShowPage(previewPage);
        }, error => ShowMessage(error is InvalidOperationException ? error.Message : "미리보기를 만들지 못했습니다.", error));
    }

    private void RotateBy(int degrees) {
        double angle = Document.Angle + degrees;
        if (angle >= 180) angle -= 360;
        else if (angle < -180) angle += 360;
        ApplyAngle(angle);
    }

    private void ApplyAngle(double angle) {
        if (!Document.SetAngle(angle)) return;
        previewPage.ShowAngle(Document.Angle);
        ShowSaveState();
    }

    private async Task SavePhotoAsync() {
        // Ctrl+S로 저장할 때 입력 중인 각도까지 반영합니다.
        ApplyAngle(previewPage.InputAngle);
        string outputPath;
        using (var dialog = new SaveFileDialog {
            Title = "투명 PNG 저장", Filter = "PNG 이미지|*.png", DefaultExt = "png",
            AddExtension = true, OverwritePrompt = true, RestoreDirectory = true,
            InitialDirectory = Path.GetDirectoryName(Document.SavedPath ?? Document.SourcePath),
            FileName = Path.GetFileNameWithoutExtension(Document.SourcePath) + "_서명.png"
        }) {
            if (ShowFileDialog(dialog) != DialogResult.OK) return;
            outputPath = dialog.FileName;
        }
        await RunJobAsync("PNG 파일을 저장하는 중입니다…", async () => {
            await Document.SaveAsync(outputPath);
            ShowSaveState();
        }, error => {
            ClosePending = false;
            ShowSaveState();
        });
    }

    private void OpenSavedFolder(object sender, EventArgs e) {
        if (!Document.LastSaveSucceeded) return;
        try {
            var process = System.Diagnostics.Process.Start("explorer.exe", "/select,\"" + Document.SavedPath + "\"");
            if (process != null) process.Dispose();
        }
        catch (Exception error) { ShowMessage("저장 폴더를 열지 못했습니다.", error); }
    }

    protected override void Dispose(bool disposing) {
        if (IsDisposed) return;
        base.Dispose(disposing);
        if (!disposing) return;
        Document.Dispose();
        ui.Dispose();
    }
}
'@
    Add-Type -TypeDefinition $appSource -ReferencedAssemblies 'System.Drawing.dll', 'System.Windows.Forms.dll'
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $form = [WorkflowForm]::new($InputFiles)
    try { [System.Windows.Forms.Application]::Run($form) }
    finally { $form.Dispose() }
}
catch {
    [System.Windows.Forms.MessageBox]::Show(
        "서명 변환기를 실행하지 못했습니다.`r`n$($_.Exception.Message)",
        '서명 변환기', 'OK', 'Error'
    ) | Out-Null
    exit 1
}
