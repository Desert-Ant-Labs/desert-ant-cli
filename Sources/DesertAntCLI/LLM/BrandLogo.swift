import Foundation
#if os(macOS)
import CoreGraphics
import ImageIO
#endif

/// Official Desert Ant Labs brand lockup (`brand/packages/web/assets/logo/lockup-cream-2x.png`
/// and `mark.svg` geometry) embedded for zero-dependency benchmark card rendering.
enum BrandLogo {
    /// Exact content bounding box inside `lockup-cream-2x.png` (722x228 -> 570x76, 2x of 285x38).
    static let contentCropX = 76
    static let contentCropY = 76
    static let contentCropWidth = 570
    static let contentCropHeight = 76
    static let aspectRatio: Double = 285.0 / 38.0

    /// Official `mark.svg` 7-rect pixel asterisk path on a 40x38 plate (`rx="9"`).
    static let markPath = "M17.9 7.5H22.1V30.5H17.9Z M22.1 16.72H26.3V21.15H22.1Z M13.7 16.72H17.9V21.15H13.7Z M26.3 12.43H30.5V16.85H26.3Z M9.5 12.43H13.7V16.85H9.5Z M26.3 21.15H30.5V25.57H26.3Z M9.5 21.15H13.7V25.57H9.5Z"

    /// Base64-encoded official `lockup-cream-2x.png` (#FBFAF4 cream background, Inclusive Sans wordmark).
    static let lockupCream2xBase64: String = """
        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
        im9r1qxXNlq+YrXdxg47uaoOjSUwHQixA/HGxcVlyqSxQY+Cli5fqXfMmnUbbYodd+7c2X/gT6k7
        +gUE+PsFPH36JGu2rO7ZsmXLni1H9mweHkWTJk2qYkCq2adOnw7wvyPfP8A/4N79+ylTpMyQMX36
        dOnc3DJ6eBQr/M7bcl4qZqTJXVrarl+/4R/6U6SpLLu7/Jc9W9YsufPkKvR2QRXbrl3/+8yZs5cv
        /3Xp8hXpj5CTypotS/u2rfLkzhV2wIMHD48dP9Gv/0Dvq9dUvJIbzKIly/T2li9XRnPw0PYdu318
        fGO3z+7p06cnT56+4u0t1026Dl1cksqfKFu2rDncs1UoXzZNmjRRfgf7uaqmkXfQX395//33jWt/
        /33r5q2UKVNmyZolp3v2atWq5M6VU8W94OBg+QUuXrp87vzFCxcuJUqUKHfunDlz5sjh7l6k8NsZ
        MmRQ0SLf9tDhI5eveMsbNqzwefzkcdrXXkuXXv5LlyNH9pLFPaShV36ccnrEDsSzL0YM3rBpi944
        j1Wr144bPUKviyrco0ePFi5evmTpiqPHjhscJneCDzu3b9Wimbz/lS3Onrsg1eXVXmutuT3UqV2z
        a5cOlSqWVza6efP2z7PmSFXe+KcUePONTh3bN274fsaMGQ2/n5IA4VmvyY2bty13bdmwukCB/PLJ
        33/fnDJ12tz5iyyPKV+2zI0bN1q17WLNRNr+/gElSlW03P5B8yafDeinYs+hQ0duap2RCv37Tho/
        unzlGpp712/c1KlDO2WFzh/23LZ9l+X2cWNGtG7ZXD559uzZkmUrJ02eqvebiC6d2rVt20ozI/6+
        b7+9XdW4Jlds3YbN333/s8E7tFSpkl9PnhD2slShf+gmH7S1PMzNNePhg3uU7aSSMGny1z/8ONPg
        GPmrdfuwk03lw85de73WrFu5em2Uf1A3N9d679ft1qVD/vxvKCfGA7SIZ5kzZxoxTPdxWSl2jxw5
        ZvDlUuOcNv37t4uU+nzwcOPMoULHi0z9Zsa7Zau0atvZ399fWeHx48fjJ06pULnG19NmWFkl3bhp
        S6OmrapV9zx6/ISyjjSzfzpwaGGP0nIuUf6U8xcuDRw0LH9Bj1FjJxovwePv5y8HP9TyMnSeA2ln
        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
        VENHAAAAAElFTkSuQmCC
        """

    #if os(macOS)
    static func lockupCreamCGImage() -> CGImage? {
        guard let data = Data(base64Encoded: lockupCream2xBase64, options: .ignoreUnknownCharacters) else {
            return nil
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let crop = CGRect(
            x: contentCropX,
            y: contentCropY,
            width: contentCropWidth,
            height: contentCropHeight
        )
        return full.cropping(to: crop) ?? full
    }
    #endif
}
