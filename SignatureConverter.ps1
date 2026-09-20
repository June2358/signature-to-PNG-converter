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
using System.ComponentModel;

// 이미지 처리
public static class SignatureEngine
{
    public static Bitmap Rotate(Bitmap source, double degrees)
    {
        if (source == null) throw new ArgumentNullException("source");
        degrees = ((degrees % 360.0) + 360.0) % 360.0;
        double quarters = Math.Round(degrees / 90.0);
        if (Math.Abs(degrees - quarters * 90.0) < 0.00001)
        {
            Bitmap exact = (Bitmap)source.Clone();
            switch (((int)quarters) % 4)
            {
                case 1: exact.RotateFlip(RotateFlipType.Rotate90FlipNone); break;
                case 2: exact.RotateFlip(RotateFlipType.Rotate180FlipNone); break;
                case 3: exact.RotateFlip(RotateFlipType.Rotate270FlipNone); break;
            }
            return exact;
        }
        double radians = degrees * Math.PI / 180.0;
        double c = Math.Abs(Math.Cos(radians));
        double s = Math.Abs(Math.Sin(radians));
        int width = (int)Math.Ceiling(source.Width * c + source.Height * s);
        int height = (int)Math.Ceiling(source.Width * s + source.Height * c);
        // 회전 결과의 픽셀 수를 제한해 과도한 메모리 할당을 방지합니다.
        if ((long)width * height > 26000000)
            throw new InvalidOperationException("이미지가 너무 커집니다. 서명 주변을 먼저 자른 뒤 회전해 주세요.");
        Bitmap result = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        try
        {
            result.SetResolution(96, 96);
            using (Graphics g = Graphics.FromImage(result))
            using (ImageAttributes attributes = new ImageAttributes())
            {
                g.Clear(Color.Transparent);
                g.CompositingMode = CompositingMode.SourceCopy;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.TranslateTransform(width / 2.0f, height / 2.0f);
                g.RotateTransform((float)degrees);
                g.TranslateTransform(-source.Width / 2.0f, -source.Height / 2.0f);
                attributes.SetWrapMode(WrapMode.TileFlipXY);
                g.DrawImage(source, new Rectangle(0, 0, source.Width, source.Height),
                            0, 0, source.Width, source.Height, GraphicsUnit.Pixel, attributes);
            }
            return result;
        }
        catch { result.Dispose(); throw; }
    }

    public static Bitmap Crop(Bitmap source, Rectangle selection)
    {
        if (source == null) throw new ArgumentNullException("source");
        Rectangle bounds = Rectangle.Intersect(new Rectangle(0, 0, source.Width, source.Height), selection);
        if (bounds.Width < 3 || bounds.Height < 3)
            throw new ArgumentException("서명 주변을 드래그하여 영역을 선택해 주세요.");
        return source.Clone(bounds, PixelFormat.Format32bppArgb);
    }

    public static Bitmap LoadBitmap(string path, int maxDimension)
    {
        if (String.IsNullOrWhiteSpace(path) || !File.Exists(path))
            throw new FileNotFoundException("이미지 파일을 찾을 수 없습니다.", path);

        using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (Image source = Image.FromStream(stream, true, true))
        {
            ApplyExifOrientation(source);

            int width = source.Width;
            int height = source.Height;
            int longest = Math.Max(width, height);
            if (longest > maxDimension)
            {
                double ratio = (double)maxDimension / longest;
                width = Math.Max(1, (int)Math.Round(width * ratio));
                height = Math.Max(1, (int)Math.Round(height * ratio));
            }

            Bitmap result = new Bitmap(width, height, PixelFormat.Format32bppArgb);
            try {
                result.SetResolution(96.0f, 96.0f);
                using (Graphics graphics = Graphics.FromImage(result))
                using (ImageAttributes attributes = new ImageAttributes())
                {
                    graphics.Clear(Color.White);
                    graphics.CompositingMode = CompositingMode.SourceOver;
                    graphics.CompositingQuality = CompositingQuality.HighQuality;
                    graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
                    graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    graphics.SmoothingMode = SmoothingMode.HighQuality;
                    attributes.SetWrapMode(WrapMode.TileFlipXY);
                    graphics.DrawImage(
                        source,
                        new Rectangle(0, 0, width, height),
                        0,
                        0,
                        source.Width,
                        source.Height,
                        GraphicsUnit.Pixel,
                        attributes
                    );
                }
                return result;
            } catch { result.Dispose(); throw; }
        }
    }

    public static Bitmap Process(Bitmap source)
    {
        if (source == null)
            throw new ArgumentNullException("source");

        int width = source.Width;
        int height = source.Height;
        int pixelCount = checked(width * height);

        byte[] gray = ReadGrayscale(source);
        byte[] contrast = CalculateLocalContrast(gray, width, height);

        long[] histogram = new long[256];
        for (int index = 0; index < contrast.Length; index++)
            histogram[contrast[index]]++;

        int automatic = CalculateOtsuThreshold(histogram, pixelCount);
        automatic = Math.Max(10, Math.Min(96, automatic));
        int applied = (int)Math.Round(automatic - 2.75);
        applied = Math.Max(4, Math.Min(120, applied));

        byte[] alpha = BuildSmoothAlpha(contrast, applied);
        // 가장자리에 닿은 긴 서명 획은 유지하고 고립된 점만 제거합니다.
        RemoveIsolatedPixels(alpha, width, height);

        Rectangle bounds = FindInkBounds(alpha, width, height);
        if (bounds.Width <= 0 || bounds.Height <= 0)
            throw new InvalidOperationException("서명을 찾지 못했습니다. 획이 포함되도록 영역을 다시 선택해 주세요.");

        // 전체 크기의 중간 비트맵 없이 서명과 여백에 필요한 영역만 생성합니다.
        int padding = (int)Math.Round(Math.Max(bounds.Width, bounds.Height) * 0.04);
        padding = Math.Max(12, Math.Min(80, padding));

        int left = Math.Max(0, bounds.Left - padding);
        int top = Math.Max(0, bounds.Top - padding);
        int right = Math.Min(width, bounds.Right + padding);
        int bottom = Math.Min(height, bounds.Bottom + padding);
        Rectangle padded = Rectangle.FromLTRB(left, top, right, bottom);

        return CreateBlackAlphaBitmap(alpha, width, padded);
    }

    public static void SavePng(Bitmap image, string path)
    {
        if (image == null)
            throw new ArgumentNullException("image");
        string directory = Path.GetDirectoryName(path);
        if (!String.IsNullOrEmpty(directory))
            Directory.CreateDirectory(directory);
        // 임시 파일에 저장을 마친 뒤 교체해 쓰기 실패 시 기존 결과를 보존합니다.
        string fullPath = Path.GetFullPath(path);
        string temporary = Path.Combine(Path.GetDirectoryName(fullPath), ".signature-" + Guid.NewGuid().ToString("N") + ".tmp");
        try {
            using (FileStream stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                image.Save(stream, ImageFormat.Png);
                stream.Flush(true);
            }
            if (File.Exists(fullPath)) File.Replace(temporary, fullPath, null);
            else File.Move(temporary, fullPath);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }

    private static void ApplyExifOrientation(Image image)
    {
        const int OrientationId = 0x0112;
        try
        {
            if (Array.IndexOf(image.PropertyIdList, OrientationId) < 0)
                return;

            PropertyItem property = image.GetPropertyItem(OrientationId);
            int orientation = BitConverter.ToUInt16(property.Value, 0);
            RotateFlipType transform = RotateFlipType.RotateNoneFlipNone;
            switch (orientation)
            {
                case 2: transform = RotateFlipType.RotateNoneFlipX; break;
                case 3: transform = RotateFlipType.Rotate180FlipNone; break;
                case 4: transform = RotateFlipType.Rotate180FlipX; break;
                case 5: transform = RotateFlipType.Rotate90FlipX; break;
                case 6: transform = RotateFlipType.Rotate90FlipNone; break;
                case 7: transform = RotateFlipType.Rotate270FlipX; break;
                case 8: transform = RotateFlipType.Rotate270FlipNone; break;
            }
            if (transform != RotateFlipType.RotateNoneFlipNone)
                image.RotateFlip(transform);
        }
        catch
        {
            // EXIF 방향 정보가 손상된 사진은 저장된 픽셀 방향으로 처리합니다.
        }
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
                int target = y * width;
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
                    gray[target + x] = (byte)luminance;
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
        int radius = Math.Min(width, height) / 24;
        radius = Math.Max(12, Math.Min(120, radius));

        int[] columnSums = new int[width];
        int firstBottom = Math.Min(height - 1, radius);
        for (int y = 0; y <= firstBottom; y++)
        {
            int rowStart = y * width;
            for (int x = 0; x < width; x++)
                columnSums[x] += gray[rowStart + x];
        }

        byte[] result = new byte[checked(width * height)];
        for (int y = 0; y < height; y++)
        {
            if (y > 0)
            {
                int removeY = y - radius - 1;
                if (removeY >= 0)
                {
                    int removeStart = removeY * width;
                    for (int x = 0; x < width; x++)
                        columnSums[x] -= gray[removeStart + x];
                }

                int addY = y + radius;
                if (addY < height)
                {
                    int addStart = addY * width;
                    for (int x = 0; x < width; x++)
                        columnSums[x] += gray[addStart + x];
                }
            }

            int top = Math.Max(0, y - radius);
            int bottom = Math.Min(height - 1, y + radius);
            int verticalCount = bottom - top + 1;

            long windowSum = 0;
            int firstRight = Math.Min(width - 1, radius);
            for (int x = 0; x <= firstRight; x++)
                windowSum += columnSums[x];

            int rowOffset = y * width;
            for (int x = 0; x < width; x++)
            {
                int left = Math.Max(0, x - radius);
                int right = Math.Min(width - 1, x + radius);
                int area = (right - left + 1) * verticalCount;
                int localMean = (int)((windowSum + area / 2) / area);
                int difference = localMean - gray[rowOffset + x];
                result[rowOffset + x] = (byte)Math.Max(0, Math.Min(255, difference));

                int removeX = x - radius;
                if (removeX >= 0)
                    windowSum -= columnSums[removeX];
                int addX = x + radius + 1;
                if (addX < width)
                    windowSum += columnSums[addX];
            }
        }
        return result;
    }

    private static int CalculateOtsuThreshold(long[] histogram, int total)
    {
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

            long foregroundWeight = total - backgroundWeight;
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

    private static byte[] BuildSmoothAlpha(byte[] contrast, int threshold)
    {
        double low = Math.Max(2.0, threshold * 0.45);
        double high = Math.Max(low + 18.0, threshold * 2.4 + 10.0);
        high = Math.Min(235.0, high);
        byte[] lookup = new byte[256];
        for (int value = 0; value < 256; value++)
        {
            double normalized = (value - low) / (high - low);
            if (normalized <= 0.0)
            {
                lookup[value] = 0;
            }
            else if (normalized >= 1.0)
            {
                lookup[value] = 255;
            }
            else
            {
                double smooth = normalized * normalized * (3.0 - 2.0 * normalized);
                lookup[value] = (byte)Math.Round(smooth * 255.0);
            }
        }
        // 더 이상 사용하지 않는 대비 버퍼를 알파 값 저장에 재사용합니다.
        for (int index = 0; index < contrast.Length; index++) contrast[index] = lookup[contrast[index]];
        return contrast;
    }

    private static void RemoveIsolatedPixels(byte[] alpha, int width, int height)
    {
        byte[] original = (byte[])alpha.Clone();
        for (int y = 1; y < height - 1; y++)
        {
            for (int x = 1; x < width - 1; x++)
            {
                int index = y * width + x;
                if (original[index] == 0)
                    continue;

                int neighbours = 0;
                for (int yy = -1; yy <= 1; yy++)
                {
                    for (int xx = -1; xx <= 1; xx++)
                    {
                        if (xx == 0 && yy == 0) continue;
                        if (original[index + yy * width + xx] >= 14) neighbours++;
                    }
                }

                if (neighbours == 0 || (neighbours == 1 && original[index] < 160))
                    alpha[index] = 0;
            }
        }
    }

    private static Rectangle FindInkBounds(byte[] alpha, int width, int height)
    {
        int[] rowCounts = new int[height];
        int[] columnCounts = new int[width];
        const int VisibleAlpha = 24;

        for (int y = 0; y < height; y++)
        {
            int start = y * width;
            for (int x = 0; x < width; x++)
            {
                if (alpha[start + x] >= VisibleAlpha)
                {
                    rowCounts[y]++;
                    columnCounts[x]++;
                }
            }
        }

        int minimumRowPixels = Math.Max(2, width / 1500);
        int minimumColumnPixels = Math.Max(2, height / 1500);
        int top = -1, bottom = -1, left = -1, right = -1;

        for (int y = 0; y < height; y++)
        {
            if (rowCounts[y] >= minimumRowPixels)
            {
                if (top < 0) top = y;
                bottom = y;
            }
        }
        for (int x = 0; x < width; x++)
        {
            if (columnCounts[x] >= minimumColumnPixels)
            {
                if (left < 0) left = x;
                right = x;
            }
        }

        if (top < 0 || left < 0)
            return Rectangle.Empty;
        return Rectangle.FromLTRB(left, top, right + 1, bottom + 1);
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
                    int source = (y + bounds.Y) * sourceWidth + bounds.X;
                    for (int x = 0; x < width; x++)
                        row[x * 4 + 3] = alpha[source + x];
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
}

// 미리보기 컨트롤
// 확대와 이동은 화면에만 적용하며 이미지와 선택 영역 좌표는 유지합니다.
public sealed class CropPreview : Control
{
    private Bitmap image;
    private double zoom = 1;
    private PointF center, anchor;
    private Point panAnchor;
    private PointF panCenter;
    private bool selecting, panning;
    public Rectangle Selection { get; private set; }
    public event EventHandler SelectionChanged;
    public event EventHandler ViewChanged;

    public CropPreview() {
        DoubleBuffered = true;
        ResizeRedraw = true;
        Cursor = Cursors.Cross;
        TabStop = true;
        AccessibleName = "자를 사진: 휠로 확대, 왼쪽 드래그로 선택, 오른쪽 드래그로 이동";
    }

    public Bitmap Image {
        get { return image; }
        set { image = value; ClearSelection(); FitImage(); }
    }
    public double Zoom { get { return zoom; } }
    private double ScaleFactor {
        get { return image == null ? 1 : Math.Max(0.0001, Math.Min((double)ClientSize.Width / image.Width, (double)ClientSize.Height / image.Height) * zoom); }
    }
    public RectangleF DisplayBounds {
        get {
            if (image == null) return RectangleF.Empty;
            double scale = ScaleFactor;
            return new RectangleF((float)(Width / 2.0 - center.X * scale), (float)(Height / 2.0 - center.Y * scale),
                                  (float)(image.Width * scale), (float)(image.Height * scale));
        }
    }
    private PointF ToImage(Point point) {
        RectangleF bounds = DisplayBounds;
        return new PointF((float)Math.Max(0, Math.Min(image.Width, (point.X - bounds.X) / ScaleFactor)),
                          (float)Math.Max(0, Math.Min(image.Height, (point.Y - bounds.Y) / ScaleFactor)));
    }
    private void ClampCenter() {
        if (image == null) return;
        float halfWidth = (float)(Width / (2 * ScaleFactor)), halfHeight = (float)(Height / (2 * ScaleFactor));
        center.X = halfWidth * 2 >= image.Width ? image.Width / 2f : Math.Max(halfWidth, Math.Min(image.Width - halfWidth, center.X));
        center.Y = halfHeight * 2 >= image.Height ? image.Height / 2f : Math.Max(halfHeight, Math.Min(image.Height - halfHeight, center.Y));
    }
    public void FitImage() {
        zoom = 1;
        center = image == null ? PointF.Empty : new PointF(image.Width / 2f, image.Height / 2f);
        NotifyView();
    }
    public void SetZoom(double value, Point screenAnchor) {
        if (image == null || selecting || panning) return;
        PointF imageAnchor = ToImage(screenAnchor);
        zoom = Math.Max(1, Math.Min(8, value));
        center = new PointF((float)(imageAnchor.X - (screenAnchor.X - Width / 2.0) / ScaleFactor),
                            (float)(imageAnchor.Y - (screenAnchor.Y - Height / 2.0) / ScaleFactor));
        ClampCenter();
        NotifyView();
    }
    private void NotifyView() {
        Invalidate();
        if (ViewChanged != null) ViewChanged(this, EventArgs.Empty);
    }
    public void ClearSelection() {
        selecting = panning = false; Capture = false; Cursor = Cursors.Cross;
        if (Selection.IsEmpty) return;
        Selection = Rectangle.Empty;
        NotifySelection();
    }
    private void NotifySelection() {
        Invalidate();
        if (SelectionChanged != null) SelectionChanged(this, EventArgs.Empty);
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (image == null || !DisplayBounds.Contains(e.Location)) return;
        Focus();
        if (e.Button == MouseButtons.Right || e.Button == MouseButtons.Middle) {
            panAnchor = e.Location; panCenter = center; panning = true; Capture = true; Cursor = Cursors.SizeAll;
        } else if (e.Button == MouseButtons.Left) {
            anchor = ToImage(e.Location); selecting = true; Capture = true;
            Selection = Rectangle.Empty; NotifySelection();
        }
    }
    private void ExtendSelection(Point point) {
        PointF current = ToImage(point);
        Rectangle next = Rectangle.FromLTRB((int)Math.Floor(Math.Min(anchor.X, current.X)), (int)Math.Floor(Math.Min(anchor.Y, current.Y)),
                                           (int)Math.Ceiling(Math.Max(anchor.X, current.X)), (int)Math.Ceiling(Math.Max(anchor.Y, current.Y)));
        if (next == Selection) return;
        Selection = next; NotifySelection();
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (image == null) return;
        if (selecting) ExtendSelection(e.Location);
        if (panning) {
            center = new PointF((float)(panCenter.X - (e.X - panAnchor.X) / ScaleFactor), (float)(panCenter.Y - (e.Y - panAnchor.Y) / ScaleFactor));
            ClampCenter(); Invalidate();
        }
    }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (selecting && e.Button == MouseButtons.Left) {
            ExtendSelection(e.Location); selecting = false;
            if (Selection.Width < 3 || Selection.Height < 3) ClearSelection();
        }
        panning = false; Capture = false; Cursor = Cursors.Cross;
    }
    protected override void OnMouseCaptureChanged(EventArgs e) {
        base.OnMouseCaptureChanged(e);
        if (!Capture) { selecting = panning = false; Cursor = Cursors.Cross; }
    }
    protected override void OnMouseWheel(MouseEventArgs e) {
        base.OnMouseWheel(e);
        SetZoom(zoom * Math.Pow(1.2, e.Delta / 120.0), e.Location);
    }
    protected override bool IsInputKey(Keys keyData) {
        Keys key = keyData & Keys.KeyCode;
        return key == Keys.Left || key == Keys.Right || key == Keys.Up || key == Keys.Down || base.IsInputKey(keyData);
    }
    protected override void OnKeyDown(KeyEventArgs e) {
        base.OnKeyDown(e);
        float distance = (float)(32 / ScaleFactor);
        if (e.KeyCode == Keys.Left) center.X -= distance;
        else if (e.KeyCode == Keys.Right) center.X += distance;
        else if (e.KeyCode == Keys.Up) center.Y -= distance;
        else if (e.KeyCode == Keys.Down) center.Y += distance;
        else return;
        ClampCenter(); Invalidate(); e.Handled = true;
    }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        if (image == null) return;
        RectangleF bounds = DisplayBounds;
        RectangleF visible = RectangleF.Intersect(bounds, ClientRectangle);
        if (visible.IsEmpty) return;
        float scale = (float)ScaleFactor;
        e.Graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
        e.Graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
        // 확대 배율과 관계없이 화면에 보이는 영역만 그립니다.
        e.Graphics.DrawImage(image, visible, new RectangleF((visible.X-bounds.X)/scale, (visible.Y-bounds.Y)/scale,
                                                           visible.Width/scale, visible.Height/scale), GraphicsUnit.Pixel);
        if (Selection.IsEmpty) return;
        RectangleF selected = new RectangleF(bounds.X + Selection.X*scale, bounds.Y + Selection.Y*scale, Selection.Width*scale, Selection.Height*scale);
        using (Region outside = new Region(visible))
        using (Brush shade = new SolidBrush(Color.FromArgb(100, 0, 0, 0)))
        using (Pen pen = new Pen(Color.FromArgb(19, 155, 119), 2)) {
            outside.Exclude(selected); e.Graphics.FillRegion(shade, outside);
            e.Graphics.DrawRectangle(pen, selected.X, selected.Y, selected.Width, selected.Height);
            foreach (PointF corner in new PointF[] { new PointF(selected.Left,selected.Top), new PointF(selected.Right,selected.Top), new PointF(selected.Left,selected.Bottom), new PointF(selected.Right,selected.Bottom) }) {
                e.Graphics.FillRectangle(Brushes.White,corner.X-3,corner.Y-3,6,6);
                e.Graphics.DrawRectangle(pen,corner.X-3,corner.Y-3,6,6);
            }
        }
    }
    protected override void OnResize(EventArgs e) { base.OnResize(e); ClampCenter(); Invalidate(); }
}


// 미리보기는 그리기 변환만 적용하고 실제 이미지 회전은 저장할 때 한 번 수행합니다.
public sealed class RotationPreview : Control
{
    private Bitmap preview;
    private readonly TextureBrush checker;
    private bool whiteBackground;
    private double angle;
    private bool guides;
    public double Angle
    {
        get { return angle; }
        set { angle = value; Invalidate(); }
    }
    public bool Guides
    {
        get { return guides; }
        set { guides = value; Invalidate(); }
    }
    public bool WhiteBackground {
        get { return whiteBackground; }
        set { if (whiteBackground == value) return; whiteBackground = value; Invalidate(); }
    }

    public RotationPreview()
    {
        DoubleBuffered = true;
        ResizeRedraw = true;
        BackColor = Color.White;
        using (Bitmap tile = new Bitmap(32, 32)) {
            using (Graphics g = Graphics.FromImage(tile)) {
                g.Clear(Color.White);
                using (Brush shade = new SolidBrush(Color.FromArgb(232, 236, 234))) {
                    g.FillRectangle(shade, 0, 0, 16, 16);
                    g.FillRectangle(shade, 16, 16, 16, 16);
                }
            }
            checker = new TextureBrush(tile);
        }
    }

    public void SetPreviewImage(Bitmap source)
    {
        Bitmap next = null;
        if (source != null)
        {
            double scale = Math.Min(1.0, 1000.0 / Math.Max(source.Width, source.Height));
            next = new Bitmap(Math.Max(1, (int)Math.Round(source.Width * scale)),
                              Math.Max(1, (int)Math.Round(source.Height * scale)),
                              PixelFormat.Format32bppArgb);
            try
            {
                using (Graphics g = Graphics.FromImage(next))
                using (ImageAttributes a = new ImageAttributes())
                {
                    g.Clear(Color.Transparent);
                    g.CompositingMode = CompositingMode.SourceCopy;
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    a.SetWrapMode(WrapMode.TileFlipXY);
                    g.DrawImage(source, new Rectangle(0, 0, next.Width, next.Height),
                                0, 0, source.Width, source.Height, GraphicsUnit.Pixel, a);
                }
            }
            catch { next.Dispose(); throw; }
        }
        Bitmap previous = preview;
        preview = next;
        if (previous != null) previous.Dispose();
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        Graphics g = e.Graphics;
        if (whiteBackground) g.Clear(Color.White);
        else g.FillRectangle(checker, ClientRectangle);
        if (guides)
        {
            using (Pen pen = new Pen(Color.FromArgb(100, 90, 135, 185), 1))
            {
                for (int y = Height / 2 % 48; y < Height; y += 48)
                    g.DrawLine(pen, 0, y, Width, y);
            }
        }
        if (preview == null || Width <= 24 || Height <= 24) return;
        // 회전 중 크기가 들쭉날쭉하지 않도록 대각선 기준 배율을 유지합니다.
        double diagonal = Math.Sqrt((double)preview.Width * preview.Width +
                                    (double)preview.Height * preview.Height);
        float scale = (float)Math.Min((Width - 24) / diagonal, (Height - 24) / diagonal);
        GraphicsState state = g.Save();
        try
        {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.TranslateTransform(Width / 2.0f, Height / 2.0f);
            g.RotateTransform((float)angle);
            g.ScaleTransform(scale, scale);
            g.TranslateTransform(-preview.Width / 2.0f, -preview.Height / 2.0f);
            g.DrawImage(preview, new Rectangle(0, 0, preview.Width, preview.Height),
                        0, 0, preview.Width, preview.Height, GraphicsUnit.Pixel);
        }
        finally { g.Restore(state); }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing && preview != null) { preview.Dispose(); preview = null; }
        if (disposing && checker != null) checker.Dispose();
        base.Dispose(disposing);
    }
}

// 편집 상태와 저장
// 저장용 처리 이미지와 화면용 축소 미리보기의 수명을 따로 관리합니다.
public sealed class SignatureDocument : IDisposable
{
    public Bitmap Original { get; private set; }
    public Bitmap Result { get; private set; }
    public string SourcePath { get; private set; }
    public string SavedPath { get; private set; }
    public Rectangle CropBounds { get; private set; }
    private double angle;
    public double Angle {
        get { return angle; }
        set { if (angle == value) return; angle = value; SavedPath = null; }
    }
    public void Open(string path) {
        string fullPath = Path.GetFullPath(path);
        Bitmap next = SignatureEngine.LoadBitmap(fullPath, 3600);
        Reset();
        if (Original != null) Original.Dispose();
        Original = next;
        SourcePath = fullPath;
    }
    public Bitmap CreateCrop(Rectangle selection) {
        if (Original == null) throw new InvalidOperationException("먼저 사진을 불러오세요.");
        Rectangle bounds = selection.IsEmpty ? new Rectangle(0, 0, Original.Width, Original.Height) : selection;
        return SignatureEngine.Crop(Original, bounds);
    }
    public void CommitExtraction(Bitmap next, Rectangle bounds) {
        if (next == null) throw new ArgumentNullException("next");
        if (Result != null) Result.Dispose();
        Result = next;
        CropBounds = bounds;
        Angle = 0;
        SavedPath = null;
    }
    public void Reset() {
        if (Result != null) { Result.Dispose(); Result = null; }
        CropBounds = Rectangle.Empty;
        Angle = 0;
        SavedPath = null;
    }
    public Size Save(string path) {
        if (Result == null) throw new InvalidOperationException("먼저 서명을 추출해 주세요.");
        string fullPath = Path.GetFullPath(path);
        if (String.Equals(fullPath, SourcePath, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("원본 사진은 덮어쓸 수 없습니다. 다른 이름으로 저장해 주세요.");
        if (!String.Equals(Path.GetExtension(fullPath), ".png", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("파일 이름의 확장자를 .png로 지정해 주세요.");
        using (Bitmap output = SignatureEngine.Rotate(Result, Angle)) {
            SignatureEngine.SavePng(output, fullPath);
            SavedPath = fullPath;
            return output.Size;
        }
    }
    public void Dispose() {
        Reset();
        if (Original != null) { Original.Dispose(); Original = null; }
    }
}

// 4단계 작업 화면
public sealed class WorkflowForm : Form
{
    private readonly SignatureDocument document = new SignatureDocument();
    private readonly Color ink = Color.FromArgb(29, 43, 60), muted = Color.FromArgb(102, 116, 132), accent = Color.FromArgb(32, 105, 92);
    private readonly Button[] steps = new Button[4];
    private readonly CropPreview crop = new CropPreview();
    private readonly RotationPreview preview = new RotationPreview();
    private readonly Panel canvas = new Panel(), landing = new Panel();
    private readonly FlowLayoutPanel options = new FlowLayoutPanel();
    private readonly Panel imageArea = new Panel();
    private readonly FlowLayoutPanel viewToolbar = new FlowLayoutPanel();
    private readonly TrackBar zoomSlider = new TrackBar();
    private readonly Label zoomLabel = new Label(), backgroundLabel = new Label();
    private readonly Button fit = new Button(), checkerButton = new Button(), whiteButton = new Button();
    private readonly BackgroundWorker extractor = new BackgroundWorker();
    private Rectangle pendingBounds;
    private bool syncingZoom, closeRequested;
    private readonly Label heading = new Label(), hint = new Label(), info = new Label(), status = new Label(), filename = new Label();
    private readonly Button next = new Button(), back = new Button(), open = new Button(), reset = new Button(), clear = new Button(), folder = new Button();
    private readonly TrackBar slider = new TrackBar();
    private readonly NumericUpDown degrees = new NumericUpDown();
    private readonly ToolTip tips = new ToolTip();
    private readonly Font actionFont = new Font("Malgun Gothic", 10, FontStyle.Bold);
    private int stage = 1;
    private bool updating, busy;
    private bool CropPending {
        get {
            if (document.Original == null || document.Result == null) return true;
            Rectangle selection = crop.Selection.IsEmpty ? new Rectangle(0,0,document.Original.Width,document.Original.Height) : crop.Selection;
            return selection != document.CropBounds;
        }
    }

    public WorkflowForm(string initialPath)
    {
        Text = "서명 변환기";
        Font = new Font("Malgun Gothic", 10);
        ForeColor = ink;
        BackColor = Color.FromArgb(243, 246, 247);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(1080, 730);
        MinimumSize = new Size(900, 680);
        StartPosition = FormStartPosition.CenterScreen;
        KeyPreview = true;
        TableLayoutPanel layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 5, ColumnCount = 1, Padding = new Padding(24, 14, 24, 12) };
        foreach (int height in new int[] { 72, 66 }) layout.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        foreach (int height in new int[] { 68, 32 }) layout.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        Controls.Add(layout);
        Panel header = new Panel { Dock = DockStyle.Fill };
        Label title = new Label { Text = "서명 변환기", Font = new Font(Font.FontFamily, 21, FontStyle.Bold), AutoSize = true, Location = new Point(0, 0) };
        filename.SetBounds(2, 43, 400, 23);
        filename.ForeColor = muted;
        filename.AutoEllipsis = true;
        FlowLayoutPanel headerActions = new FlowLayoutPanel { Dock = DockStyle.Right, Width = 284, FlowDirection = FlowDirection.RightToLeft, Padding = new Padding(0, 10, 0, 0) };
        StyleButton(open, "다른 사진 열기", false, 132);
        StyleButton(reset, "처음부터 다시", false, 132);
        headerActions.Controls.Add(open); headerActions.Controls.Add(reset);
        header.Controls.Add(title); header.Controls.Add(filename); header.Controls.Add(headerActions);
        layout.Controls.Add(header, 0, 0);
        TableLayoutPanel stepbar = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 4, RowCount = 1, Margin = new Padding(0, 4, 0, 14) };
        string[] names = { "사진 불러오기", "영역 자르기", "회전 맞추기", "PNG 저장" };
        for (int i = 0; i < 4; i++) {
            stepbar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25));
            Button button = new Button();
            StyleButton(button, (i + 1) + "   " + names[i], false, 200);
            button.Dock = DockStyle.Fill;
            button.Margin = new Padding(i == 0 ? 0 : 5, 0, i == 3 ? 0 : 5, 0);
            int target = i + 1;
            button.Click += delegate { Navigate(target); };
            steps[i] = button; stepbar.Controls.Add(button, i, 0);
        }
        layout.Controls.Add(stepbar, 0, 1);
        TableLayoutPanel workspace = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, Margin = Padding.Empty };
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 282));
        canvas.Dock = DockStyle.Fill; canvas.BackColor = Color.White; canvas.Margin = new Padding(0, 0, 16, 0);
        crop.Dock = DockStyle.Fill; crop.BackColor = Color.White;
        preview.Dock = DockStyle.Fill; landing.Dock = DockStyle.Fill;
        Label empty = new Label { Dock = DockStyle.Fill, Text = "+\r\n\r\n서명 사진을 여기에 놓으세요\r\n\r\nJPG · PNG · BMP · GIF · TIFF\r\n\r\n또는 아래 ‘사진 불러오기’를 누르세요", TextAlign = ContentAlignment.MiddleCenter, ForeColor = muted, Font = new Font(Font.FontFamily, 13) };
        landing.Controls.Add(empty);
        imageArea.Dock = DockStyle.Fill;
        imageArea.Controls.Add(crop); imageArea.Controls.Add(preview); imageArea.Controls.Add(landing);
        canvas.Controls.Add(imageArea);
        viewToolbar.Dock = DockStyle.Top; viewToolbar.Height = 48; viewToolbar.WrapContents = false;
        viewToolbar.Padding = new Padding(8, 6, 0, 0);
        zoomLabel.AutoSize = false; zoomLabel.Width = 106; zoomLabel.Height = 32; zoomLabel.TextAlign = ContentAlignment.MiddleLeft;
        zoomSlider.Minimum = 100; zoomSlider.Maximum = 800; zoomSlider.Value = 100; zoomSlider.SmallChange = 25; zoomSlider.LargeChange = 100;
        zoomSlider.TickStyle = TickStyle.None; zoomSlider.AutoSize = false; zoomSlider.Size = new Size(140, 32);
        zoomSlider.AccessibleName = "사진 확대 배율";
        StyleButton(fit, "전체 사진", false, 92); fit.Height = 32;
        fit.Click += delegate { crop.FitImage(); };
        zoomSlider.ValueChanged += delegate { if (!syncingZoom) crop.SetZoom(zoomSlider.Value / 100.0, new Point(crop.Width/2,crop.Height/2)); };
        crop.ViewChanged += delegate {
            syncingZoom = true;
            zoomSlider.Value = Math.Max(100,Math.Min(800,(int)Math.Round(crop.Zoom*100)));
            zoomLabel.Text = "화면 확대 " + zoomSlider.Value + "%";
            syncingZoom = false;
        };
        backgroundLabel.Text = "미리보기 배경"; backgroundLabel.AutoSize = false; backgroundLabel.Width = 110; backgroundLabel.Height = 32; backgroundLabel.TextAlign = ContentAlignment.MiddleLeft;
        StyleButton(checkerButton, "체크무늬", true, 94); StyleButton(whiteButton, "흰 배경", false, 94);
        checkerButton.Height = whiteButton.Height = 32;
        checkerButton.Click += delegate { SetBackground(false); };
        whiteButton.Click += delegate { SetBackground(true); };
        viewToolbar.Controls.AddRange(new Control[] { zoomLabel, zoomSlider, fit, backgroundLabel, checkerButton, whiteButton });
        canvas.Controls.Add(viewToolbar);
        crop.FitImage();
        workspace.Controls.Add(canvas, 0, 0);
        Panel sidebar = new Panel { Dock = DockStyle.Fill, BackColor = Color.White, Padding = new Padding(20), Margin = Padding.Empty };
        TableLayoutPanel side = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 4 };
        side.RowStyles.Add(new RowStyle(SizeType.Absolute, 42));
        side.RowStyles.Add(new RowStyle(SizeType.Absolute, 78));
        side.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        side.RowStyles.Add(new RowStyle(SizeType.Absolute, 56));
        heading.Dock = DockStyle.Fill; heading.Font = new Font(Font.FontFamily, 15, FontStyle.Bold);
        hint.Dock = DockStyle.Fill; hint.ForeColor = muted;
        options.Dock = DockStyle.Fill; options.FlowDirection = FlowDirection.TopDown; options.WrapContents = false; options.AutoScroll = true;
        info.Dock = DockStyle.Fill; info.ForeColor = muted;
        side.Controls.Add(heading, 0, 0); side.Controls.Add(hint, 0, 1); side.Controls.Add(options, 0, 2); side.Controls.Add(info, 0, 3);
        sidebar.Controls.Add(side); workspace.Controls.Add(sidebar, 1, 0); layout.Controls.Add(workspace, 0, 2);
        Panel footer = new Panel { Dock = DockStyle.Fill, Padding = new Padding(0, 14, 0, 6), Margin = Padding.Empty };
        StyleButton(back, "←  이전 단계", false, 140); StyleButton(next, "사진 불러오기", true, 238);
        back.Dock = DockStyle.Left; next.Dock = DockStyle.Right;
        footer.Controls.Add(back); footer.Controls.Add(next); layout.Controls.Add(footer, 0, 3);
        status.Dock = DockStyle.Fill; status.TextAlign = ContentAlignment.MiddleLeft; status.AutoEllipsis = true; status.ForeColor = muted;
        layout.Controls.Add(status, 0, 4);
        StyleButton(clear, "선택 영역 지우기", false, 224);
        clear.Click += delegate { crop.ClearSelection(); SetStatus("선택을 지웠습니다. 서명 주변을 다시 드래그하세요.", false); };
        slider.Minimum = -1800; slider.Maximum = 1800; slider.SmallChange = 1; slider.LargeChange = 100; slider.TickFrequency = 900; slider.Width = 224;
        slider.AutoSize = false; slider.Height = 40; slider.Margin = new Padding(0, 0, 0, 6);
        slider.AccessibleName = "회전 각도 슬라이더";
        slider.ValueChanged += delegate { if (!updating) SetAngle(slider.Value / 10.0); };
        degrees.Minimum = -180; degrees.Maximum = 180; degrees.DecimalPlaces = 1; degrees.Increment = 0.1m; degrees.Width = 224;
        degrees.Font = new Font(Font.FontFamily, 15); degrees.AccessibleName = "회전 각도 (도)"; degrees.Margin = new Padding(0, 5, 0, 12);
        degrees.ValueChanged += delegate { if (!updating) SetAngle((double)degrees.Value); };
        StyleButton(folder, "저장 폴더 열기", false, 224);
        folder.Click += delegate {
            try { if (document.SavedPath != null) System.Diagnostics.Process.Start("explorer.exe", "/select,\"" + document.SavedPath + "\""); }
            catch (Exception ex) { SetStatus("저장 폴더를 열지 못했습니다. " + ex.Message, true); }
        };
        tips.SetToolTip(reset, "사진은 그대로 두고 자르기와 회전을 모두 초기화합니다.");
        tips.SetToolTip(slider, "방향키로 0.1°씩 조절할 수 있습니다.");
        open.Click += delegate { ChoosePhoto(); }; reset.Click += delegate { ResetEdits(); };
        back.Click += delegate { Navigate(stage - 1); };
        next.Click += delegate {
            if (stage == 1) ChoosePhoto(); else if (stage == 2) ApplyCrop(); else if (stage == 3) Navigate(4); else SavePhoto();
        };
        crop.SelectionChanged += delegate {
            if (stage == 2) UpdateSelection();
        };
        extractor.DoWork += delegate(object sender, DoWorkEventArgs e) {
            using (Bitmap input = (Bitmap)e.Argument) e.Result = SignatureEngine.Process(input);
        };
        extractor.RunWorkerCompleted += ExtractionCompleted;
        FormClosing += delegate(object sender, FormClosingEventArgs e) {
            if (busy) { closeRequested = true; e.Cancel = true; SetStatus("처리를 마친 뒤 창을 닫습니다…", false); }
        };
        AddDropTargets(this);
        Shown += delegate { if (!String.IsNullOrWhiteSpace(initialPath)) OpenPhoto(initialPath); };
        KeyDown += delegate(object sender, KeyEventArgs e) {
            if (e.Control && e.KeyCode == Keys.O) { ChoosePhoto(); e.SuppressKeyPress = true; }
            if (!busy && e.KeyCode == Keys.Escape && stage == 2) { crop.ClearSelection(); e.SuppressKeyPress = true; }
        };
        RenderStage();
    }
    private void StyleButton(Button button, string text, bool primary, int width) {
        button.Text = text; button.Width = width; button.Height = 40; button.FlatStyle = FlatStyle.Flat; button.FlatAppearance.BorderSize = 0;
        button.BackColor = primary ? accent : Color.FromArgb(233, 240, 239); button.ForeColor = primary ? Color.White : ink;
        button.Cursor = Cursors.Hand; button.Margin = new Padding(0, 0, 6, 10); button.Font = actionFont;
    }
    private void AddDropTargets(Control control) {
        if (control.AllowDrop) return;
        control.AllowDrop = true;
        control.ControlAdded += delegate(object sender, ControlEventArgs e) { AddDropTargets(e.Control); };
        control.DragEnter += delegate(object sender, DragEventArgs e) { if (!busy && e.Data.GetDataPresent(DataFormats.FileDrop)) e.Effect = DragDropEffects.Copy; };
        control.DragDrop += delegate(object sender, DragEventArgs e) {
            string[] paths = e.Data.GetData(DataFormats.FileDrop) as string[];
            if (paths != null && paths.Length > 0) { OpenPhoto(paths[0]); if (paths.Length > 1) SetStatus("한 번에 한 장씩 편집합니다. 첫 번째 사진을 불러왔습니다.", false); }
        };
        foreach (Control child in control.Controls) AddDropTargets(child);
    }
    private void SetStatus(string message, bool error) {
        status.Text = message; status.ForeColor = error ? Color.FromArgb(170, 60, 44) : muted; tips.SetToolTip(status, message);
    }
    private void SetBackground(bool white) {
        preview.WhiteBackground = white;
        checkerButton.BackColor = white ? Color.FromArgb(233,240,239) : accent;
        checkerButton.ForeColor = white ? ink : Color.White;
        whiteButton.BackColor = white ? accent : Color.FromArgb(233,240,239);
        whiteButton.ForeColor = white ? Color.White : ink;
        if (stage >= 3) SetStatus(white ? "흰 문서 위의 모습을 미리 봅니다. 저장 파일의 배경은 투명합니다." : "체크무늬는 투명한 부분입니다. 저장 파일에는 포함되지 않습니다.", false);
    }
    private void Navigate(int target) {
        if (busy || target < 1 || target > 4) return;
        if (target > 1 && document.Original == null) return;
        if (target > 2 && (document.Result == null || CropPending)) return;
        stage = target; RenderStage();
    }
    private void RenderStage() {
        SuspendLayout();
        string[] titles = { "사진을 준비하세요", "서명만 남겨보세요", "기울기를 맞추세요", "서명이 준비됐어요" };
        string[] descriptions = {
            "흰 종이에 쓴 서명 사진을 선택해 주세요. 배경은 자동으로 지워집니다.",
            "휠로 확대하고 서명 주변을 드래그하세요. 오른쪽 버튼을 누른 채 움직이면 사진이 이동합니다.",
            "슬라이더나 숫자로 각도를 조절하세요. 바뀐 방향이 바로 보입니다.",
            "배경을 바꿔 서명을 확인하세요. 미리보기 배경에 관계없이 투명 PNG로 저장합니다."
        };
        heading.Text = titles[stage - 1]; hint.Text = descriptions[stage - 1];
        filename.Text = document.Original == null ? "사진 한 장을 깔끔한 투명 서명으로" : Path.GetFileName(document.SourcePath) + "  ·  " + document.Original.Width + " × " + document.Original.Height + " px";
        tips.SetToolTip(filename, document.SourcePath ?? "사진은 이 PC 안에서만 처리합니다.");
        open.Visible = reset.Visible = document.Original != null; back.Visible = stage > 1;
        landing.Visible = stage == 1; crop.Visible = stage == 2; preview.Visible = stage >= 3; preview.Guides = stage == 3;
        viewToolbar.Visible = stage > 1;
        zoomLabel.Visible = zoomSlider.Visible = fit.Visible = stage == 2;
        backgroundLabel.Visible = checkerButton.Visible = whiteButton.Visible = stage >= 3;
        // 컨트롤 표시 상태가 바뀌어도 도구 모음의 순서를 유지합니다.
        Control[] viewControls = { zoomLabel, zoomSlider, fit, backgroundLabel, checkerButton, whiteButton };
        for (int i=0;i<viewControls.Length;i++) viewToolbar.Controls.SetChildIndex(viewControls[i],i);
        for (int i = 0; i < 4; i++) {
            steps[i].BackColor = i + 1 == stage ? accent : Color.FromArgb(229, 236, 236);
            steps[i].ForeColor = i + 1 == stage ? Color.White : ink;
            steps[i].Enabled = i == 0 || (i == 1 && document.Original != null) || (i > 1 && document.Result != null && !CropPending);
        }
        while (options.Controls.Count > 0) {
            Control child = options.Controls[0]; options.Controls.RemoveAt(0);
            if (child != slider && child != degrees && child != clear && child != folder) child.Dispose();
        }
        if (stage == 1) {
            next.Text = "사진 불러오기  →"; info.Text = "원본은 그대로 보관됩니다.\r\n사진은 외부로 전송하지 않습니다.";
            SetStatus("사진을 끌어다 놓거나 불러오세요.  ·  Ctrl+O", false);
        } else if (stage == 2) {
            options.Controls.Add(clear); UpdateSelection(); SetStatus("휠: 확대 · 오른쪽 드래그: 이동 · 왼쪽 드래그: 선택 · Esc: 선택 지우기", false);
        } else if (stage == 3) {
            options.Controls.Add(new Label { Text = "회전 각도 (°)", AutoSize = true, Margin = new Padding(0, 0, 0, 6) });
            options.Controls.Add(degrees); options.Controls.Add(slider);
            FlowLayoutPanel turns = new FlowLayoutPanel { Width = 224, Height = 48, Margin = Padding.Empty };
            Button left = new Button(), right = new Button();
            StyleButton(left, "↶  90°", false, 106); StyleButton(right, "↷  90°", false, 106);
            left.Click += delegate { SetAngle(WrapAngle(document.Angle - 90)); }; right.Click += delegate { SetAngle(WrapAngle(document.Angle + 90)); };
            turns.Controls.Add(left); turns.Controls.Add(right); options.Controls.Add(turns);
            Button zero = new Button(); StyleButton(zero, "회전 초기화  ·  0°", false, 224);
            zero.Click += delegate { SetAngle(0); SetStatus("회전 각도를 0°로 되돌렸습니다.", false); }; options.Controls.Add(zero);
            next.Text = "다음: 저장 확인  →"; info.Text = "방향키로 0.1°씩 미세 조절\r\n보조선은 저장되지 않습니다.";
            SetStatus("이미 수평이라면 바로 다음 단계로 넘어가세요. 배경 전환은 미리보기에만 적용됩니다.", false);
        } else {
            options.Controls.Add(new Label { Text = "PNG  ·  투명 배경\r\n검은색 서명\r\n\r\n회전  " + document.Angle.ToString("0.0") + "°", AutoSize = true, Margin = new Padding(0, 0, 0, 20) });
            folder.Visible = document.SavedPath != null; options.Controls.Add(folder);
            next.Text = document.SavedPath == null ? "투명 PNG 저장하기" : "다른 이름으로 저장";
            info.Text = "수정하려면 이전 단계로 돌아가세요.\r\n원본 사진에는 덮어쓰지 않습니다.";
            SetStatus(document.SavedPath == null ? "미리보기의 방향 그대로 저장됩니다." : "저장 완료  ·  " + document.SavedPath, false);
        }
        ResumeLayout(true);
    }
    private void UpdateSelection() {
        Rectangle r = crop.Selection; bool selected = r.Width >= 3 && r.Height >= 3;
        clear.Enabled = !r.IsEmpty; next.Text = selected ? "선택 영역 자르고 다음  →" : "전체 사진으로 다음  →";
        if (!CropPending && document.Result != null) next.Text = "다음: 회전 맞추기  →";
        steps[2].Enabled = steps[3].Enabled = document.Result != null && !CropPending;
        info.Text = selected ? "선택 영역\r\n" + r.Width + " × " + r.Height + " px" : "선택하지 않으면 전체 사진에서\r\n서명을 자동으로 추출합니다.";
    }
    private static double WrapAngle(double value) { return ((value + 180) % 360 + 360) % 360 - 180; }
    private void SetAngle(double value) {
        updating = true;
        try {
            value = Math.Max(-180, Math.Min(180, Math.Round(value, 1)));
            document.Angle = value; degrees.Value = (decimal)value; slider.Value = (int)Math.Round(value * 10); preview.Angle = value;
        } finally { updating = false; }
    }
    private void ChoosePhoto() {
        if (busy) return;
        using (OpenFileDialog dialog = new OpenFileDialog()) {
            dialog.Title = "서명 사진 불러오기"; dialog.Filter = "이미지 파일|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.tif;*.tiff"; dialog.RestoreDirectory = true;
            if (document.SourcePath != null) dialog.InitialDirectory = Path.GetDirectoryName(document.SourcePath);
            if (dialog.ShowDialog(this) == DialogResult.OK) OpenPhoto(dialog.FileName);
        }
    }
    private void OpenPhoto(string path) {
        if (busy) return; UseWaitCursor = true;
        try {
            document.Open(path); crop.Image = document.Original; preview.SetPreviewImage(null); SetAngle(0); stage = 2; RenderStage();
        } catch (Exception ex) { SetStatus("사진을 열지 못했습니다. JPG 또는 PNG 파일을 확인해 주세요.  " + ex.Message, true); }
        finally { UseWaitCursor = false; }
    }
    private void ApplyCrop() {
        if (busy) return;
        if (!CropPending && document.Result != null) { Navigate(3); return; }
        Bitmap input = null;
        try {
            pendingBounds = crop.Selection.IsEmpty ? new Rectangle(0,0,document.Original.Width,document.Original.Height) : crop.Selection;
            input = document.CreateCrop(pendingBounds);
            SetBusy(true);
            next.Text = "서명을 추출하는 중…";
            SetStatus("서명에서 배경을 지우는 중입니다…", false);
            extractor.RunWorkerAsync(input);
            input = null; // 이 시점부터 작업 스레드가 잘라낸 비트맵을 해제합니다.
        } catch (Exception ex) {
            if (input != null) input.Dispose();
            SetBusy(false);
            UpdateSelection();
            SetStatus("서명을 추출하지 못했습니다. " + ex.Message, true);
        }
    }
    private void SetBusy(bool value) {
        busy = value;
        UseWaitCursor = value;
        foreach (Control control in new Control[] { next, back, open, reset, options, viewToolbar, crop }) control.Enabled = !value;
        foreach (Button step in steps) step.Enabled = !value;
        if (!value && !IsDisposed) {
            for (int i=0;i<4;i++) steps[i].Enabled = i==0 || (i==1 && document.Original!=null) || (i>1 && document.Result!=null && !CropPending);
        }
    }
    private void ExtractionCompleted(object sender, RunWorkerCompletedEventArgs e) {
        Bitmap result = e.Error == null && !e.Cancelled ? (Bitmap)e.Result : null;
        if (IsDisposed) { if (result != null) result.Dispose(); return; }
        if (InvokeRequired) { BeginInvoke(new RunWorkerCompletedEventHandler(ExtractionCompleted), sender, e); return; }
        SetBusy(false);
        if (closeRequested) { if (result != null) result.Dispose(); Close(); return; }
        if (e.Error != null) {
            UpdateSelection();
            SetStatus("추출하지 못했습니다. " + e.Error.Message, true);
            return;
        }
        try {
            // 미리보기를 먼저 생성해 메모리 할당 실패 시 기존 편집 결과를 보존합니다.
            preview.SetPreviewImage(result);
            document.CommitExtraction(result,pendingBounds); result = null;
            SetAngle(0); stage = 3; RenderStage();
        } catch (Exception ex) {
            if (result != null) result.Dispose();
            UpdateSelection(); SetStatus("미리보기를 만들지 못했습니다. " + ex.Message, true);
        }
    }
    private void ResetEdits() {
        if (busy || document.Original == null) return;
        document.Reset(); preview.SetPreviewImage(null); crop.ClearSelection(); crop.FitImage(); SetAngle(0); stage = 2; RenderStage();
        SetStatus("처음 불러온 사진으로 돌아왔습니다. 자르기와 회전을 초기화했습니다.", false);
    }
    private void SavePhoto() {
        if (busy || document.Result == null) return;
        using (SaveFileDialog dialog = new SaveFileDialog()) {
            dialog.Title = "투명 PNG 저장"; dialog.Filter = "PNG 이미지|*.png"; dialog.DefaultExt = "png"; dialog.AddExtension = true;
            dialog.OverwritePrompt = true; dialog.RestoreDirectory = true; dialog.InitialDirectory = Path.GetDirectoryName(document.SourcePath);
            dialog.FileName = Path.GetFileNameWithoutExtension(document.SourcePath) + "_서명.png";
            if (dialog.ShowDialog(this) != DialogResult.OK) return;
            try {
                UseWaitCursor = true; Size size = document.Save(dialog.FileName); RenderStage(); heading.Text = "저장했어요!";
                SetStatus("저장 완료  ·  " + size.Width + " × " + size.Height + " px  ·  " + document.SavedPath, false);
            } catch (Exception ex) { SetStatus("저장하지 못했습니다. " + ex.Message, true); }
            finally { UseWaitCursor = false; }
        }
    }
    protected override void Dispose(bool disposing) {
        if (disposing) {
            crop.Image = null; document.Dispose(); tips.Dispose(); extractor.Dispose();
            foreach (Control control in new Control[] { slider, degrees, clear, folder }) if (control.Parent == null) control.Dispose();
        }
        base.Dispose(disposing);
        if (disposing) actionFont.Dispose();
    }
}
'@
    Add-Type -TypeDefinition $appSource -ReferencedAssemblies 'System.Drawing.dll', 'System.Windows.Forms.dll'
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $path = if ($InputFiles.Count -gt 0) { $InputFiles[0] } else { $null }
    $form = New-Object WorkflowForm -ArgumentList @($path)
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
