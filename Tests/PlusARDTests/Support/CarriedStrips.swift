import Foundation

/// Two short streams of 4:4:4 video for the tests, made by an M4 Mac's encoder
/// from `Pixels.pattern`: three pictures of four strips each, only the first
/// strip a key picture, every other one predicted from the strip before it.
/// They are carried because the system's software encoder makes no 4:4:4
/// (docs/protocol/ard.md 33.4), and its software decoder reads it.
///
/// `CarriedStripsTests` prints them again. In base64, a set or a strip to an
/// entry. A strip is one unit; what else the encoder put in front of the first
/// is left out.
enum CarriedStrips {
    /// Strips of 128 by 32: a picture of 128 by 128.
    static let small = stream(
        height: 32,
        sets: [
            "QAEMAf//BAgAAAMAvggAAAMAAB4XAkA=",
            "QgEBBAgAAAMAvggAAAMAAB6QAoQIOCGCHEC9yLIpf+XP4n9TcCAgEAg=",
            "RAHAY4YKZIA=",
        ],
        strips: [
            """
            KAGvoTPY+zA/ux1pcDXHjkA1wATp/ZazjNJuXhb/pG+uN88c6C/YgzK3zStOI0KDzc9WqFA4k9zFp1Gc3eIVdQKEKKsR1ISAnvkS
            Ayosyd+Mn34aWGNaDoz1y/rOBmuebmzbmHPr0lvGo+hgqjepyf1sHsZ67E/dRTG0tmJTG/gkpFgBz+is/1Uw5eUwxJvNVJ9mw1fh
            iyOnBLkc2dPOSYH3Aph2pq0RYgV66PfRUVKFLwMjMxci2QEfBMIyf2mBHpf9SeEVra8Efl1YuAlgOGBOxyd7ZzOU+toYMrh7Y4rL
            ftlZZyn+70UYitQhJeKgq+tAbsDNX4h6hl4NGCvpWW7voP7dHQJbXDIMUSzAiO5d/hvpVumSwCtDZYbYmgcT/B6qwJ0beD30VugQ
            Zd81NNxyPdO3qniM0xfkyAKVNsWrkzwEpdL9IEbF8WX8N/gI4AD7UNtAJXA=
            """,
            """
            AgHQAaxKEQPqDkP+DPFnfnUq7i6kb5TXXwSIg6bWNorUv5FBeG+6d8OgygNDTfJhnQyl0bnXRhHpv68CaetP/BLzvyZ6sxbl5tWH
            yTYZBuP6Zx3F8t/aawBdRuKL9oY6lF57ZdjqBu6Dyf7ejJVC/uUUc8x7QirTtcsxY61vXt1rwlmmB7MdyTuArE9gFsHg
            """,
            """
            AgHQAsxKEUX7pILqDiRTX1Vy7V+YSO/zA9ThjG3b2Nlpn3Pp/UXh1k3ZrYifzZF5bRSEYHuRDsRdsB//8bNYSFAm/OQNi77q9vK4
            6SWKy5cSNEcv8Ti9TiQkaIT5Yt+/u5FV6qfcU/b2zoZCLDEjd1tGOzpXzFGwKV1Q8wGnm5DlNh3oPAC82NNrI7YQ3ythABuFBX7K
            9wpYPV5NoQlbWq5ST74GR38GLpEomdS2arwSLLYismM=
            """,
            """
            AgHQA+xKEcP+VGQ2Dhf8uzfcTIzReZSY2//OAcsceMJLQ7X9iFHTYaBuMqaIQ6hf02ZwbSGOpRelx4y5+8dBI0Z7LmXPv6cIoHIg
            xoWBh5XYIQjftpxkGijmX1k11uK7D+elBtqcTrmThIVlSBy118UoGUTTYjSuBqwg4cyeFXebk2xE8uzpBggstn0cko60TgA5icjO
            87vKRVOeQ+rndnzHO6HDrTd/xL/yOuy4QuoX7aCIOg1d5QDsNhas9+V45uV7f55obVX+qUDJytnhFCI5eelLVkS/D/y1ZdRDytTO
            sGcz35xrQknqp4PhksAcmfA=
            """,
            """
            AgHQBIxKPij7q/bnMpB//1m/4YkL/O3/uUoxu+OBjrC3fwecMAIUDIjseFxMCe+2vccBsiXQSod4hZ7OkQXK6Ykg2hzL8Cy4kfOV
            Ny64KbHYWSi8H+abO5zKg9FVrqQJfrzKTcEsBJqj2wuqrKTMouKU+1VVdPw=
            """,
            """
            AgHQBYxKEW3+VPCB85/wcjOfHj/h8jxnAwEak9qn3WxZUA43oZm7OGRRxaJaiImh+LKsDjKzcm5jy2o2rrr5lP6KNAgEUQ5F5S2r
            l+0GgdSms6YjbU1zT0o0fcH//3m23mE6m4gF8aJao52khWx81qe82gSkSEiFKXnjp9qb1qtnO27mLu5uf+qqnlfBdHCcpljhhCoT
            cbmESioa4Q9mIRIlJv3+K+nW0PY5zLtA72mKqZRaJC8tAd+pTnfjR0CUqb1IYAQU
            """,
            """
            AgHQBoxKEWf7rGhk8rSHnosqodw8BadXyTfk6kVn6asI3PVd5nnFBPJvzlHbUMtjH5UAEQyI3YSv8ffuSe6JCwktDtf1bMPuVtOW
            PzXdpFOOHsM0f++WDjkWGOpRd9rSopBXqscBHd2pJNDJGprovu/6SmbQntBvky3m99xjeVYxobOpUPWwIeq3ORzFYrAaTfHwSH6S
            w9dXssUb1o3s3CTCMI3LJU+8RUpMoP/CkxKnfgxqOElU3f0WE9yp0JAAl4A=
            """,
            """
            AgHQB4xKEVv+wCL8JNtp1uDR0KM3lj8iDBB3ot8uoBI08+UN+/uh388ucuHYtH/+zYc7NqCcTtEbew3EpgP7vane1naBLgOFtttM
            Lkv0OkFmi4pT//CYpaedx/UzbzAGVfmbgf45N82tJu31blFklhDg2vYC67ZUvDus47mfudHlcGWdk5igpwIRghTl5UE8ygsTi2qb
            iLhTq4C779wYe/0LF6BSvc834Lqx7ovCukxudJuQ28CfnGb85yTrY1Y=
            """,
            """
            AgHQCIxKEzOA+6jkAoKvuIH///t8cBZvGElodr+vCjpsMw3GUQxub/wv6K04NuKzZsFw48yQp+XByl8ZJiO6xYUho7PWFVATTH8v
            J6h7vX/D9SZSzS3+xoqle8+NDoGYRXWdhd54VKYYhmmxqfk3DcfZQqfkwgdUUX6FSo/zBalhA080IbgZxL17MGKO+txMzq14K3fI
            et84lCk+eCJZnKok/VPNEK4BHkccieRrv3NGabKpiVLhuTF04QUnEGYA/85ZhdPZvj74oL7Ozypa6f9+5CrUWDdSL5TmtQP0wSU2
            fEYy/AdQcias1SL0jJ9HeonaD4S7VJwCgWoLLO9IFgPG5MKGsH8IosK8Ob0zF9Q84K/IrjAvUSo0QqFXWjejolM3pvoF0I+9jD4i
            ay1u2ZDbUtfk9vokgvglvbOlAnhfAAPG
            """,
            """
            AgHQCYxKERH+wCL2VL65fvh4rHPm4vqkeFifGY7ZTSef+oi8wze+YmrGZMEnPhPlVVf93CWKNLvcVarpkRenCp+FwEM96KmEPKts
            mYGOw8g6v7DKIR6HrtS01UMN1dRqJ4XHkBZH3aLa8gfz+6IOCc5pG+b5O/3u/TzR0m4RSdXNmqeFpuzdmevYZ2UTfcNDwKa5lBFt
            oA==
            """,
            """
            AgHQCoxKEQv7rGhmDgAFu/Y9Pd3CvnmXe7D7ZfMYlD4wEqv7OrvK06HB3DH9nSf/SmHpBREp5ZcLzjgeyZFjws1+Of6wOG8oElJI
            /8LQifd/+65U791bWM9APkLdfoT9An6V/m1jFy0jgPPEvQRzCI+SGtCyLlNKxPIQzW9NL6ZUSwWzxq+AI+yui84dkKqyn8rfv074
            yA==
            """,
            """
            AgHQC4xKEcn+VGQ2Dhf8uzfcTLNUyIsL12/8sRM0kbKSld37UsbojWnR3mIvnq31GZ2RyV4n9veQSndm70Ts8/aTfhL/HyJS+eJR
            tDeK/G5rzsIT09EIMamvLjO0iJi411sS79VHd8Kwoj7QhdPCbH57dx21VajJW7PXZJVsp6sF6ZUpa1al7Q4G64RU++dWjsHi4Ykz
            b7fZ8RD79N1K4RwL1TOQz/ixPq3ehgNDj/CeV3wUXiNSGOo+/Tdnu1zbXsUgVLfZHadGsxpKEQGaFcNZIENy0qQ80NClmjYqfIHZ
            V15IADCI0vwkM7NeqfB81mvVovk2j4A=
            """,
        ]
    )
    /// `Pixels.sum` of each decoded strip.
    static let smallSums: [UInt64] = [
        0x905b8e296620dec9, 0x8005645e10a1ee4b, 0xac110c036541fe2d, 0x31d98dc40d1c5166,
        0x2c25d06a133dcf7e, 0xd50b8d0878c00a36, 0xd7cd22f07370232f, 0xb286f13dd8241344,
        0xc1316f0603945249, 0x551118191eab48ab, 0x5aef4b910d8ea845, 0xefced56ef3676d80,
    ]

    /// Strips of 128 by 48: a picture of 128 by 192, or a lower one with
    /// padding below it.
    static let tall = stream(
        height: 48,
        sets: [
            "QAEMAf//BAgAAAMAvggAAAMAAB4XAkA=",
            "QgEBBAgAAAMAvggAAAMAAB6QAoQIOCGEcQL3Isil/5c/if1NwICAQCA=",
            "RAHAY4YKZIA=",
        ],
        strips: [
            """
            KAGvoTPY+zA/ux1pcDXHjkA1wATp/ZazjNJuXhb/pG+uN88c6C/YgzK3zStOI0KDzc9WqFA4k9zFp1Gc3eIVdQKEKKsR1ISAnvkS
            Ayosyd+Mn34aWGNaDoz1y/rOBmuebmzbmHPr0lvGo+hgqjepyf1sHsZ67E/dRTG0tmJTG/gkpFgBz+is/1Uw5eUwxJvNVJ9mw1fh
            iyOnBLkc2dPOSYH3Aph2pq0RYgV66PfRUVKFLwMjMxci2QEfBMIyf2mBHpf9SeEVra8Efl1YuAlgOGBOxyd7ZzOU+toYMrh7Y4rL
            ftlZZyn+70UYitQhJeKgq+tAbsDNX4h6hl4NGCvpWW7voP7dHQJbXDIMUSzAiO5d/hvpVumSwCtDZYbYmgcT/B6qwJ0beD30VugQ
            Zd81NNxyPdO3qniM0xfkyAKVNsWrkzwEk10v4cUmrJA/z2vI/F00tZC88Keb3zT9F1jdPHmCnWzGGz4bNU76wXiJQe7/6cK+FfSl
            yoM4xxXqcxc7sA==
            """,
            """
            AgHQAaxKN7DqDjVkR6ynwlNIupelRRUr/OJgts2KdAKtU9lCJ+e68EdiEErq3XWOMRV9Jyljjb5Drt4C6wSqzlRYnV3ssKtkbmgy
            a3dH+UtozvP17/OFJq54zJRovPvlYU5kpFGsscw/8BAI4I5G+C8c0LcEzN6H+RlCtREvSIhrYlns
            """,
            """
            AgHQAsxKPqj+VGR/kL/l2b7iZBuSvktttUeVcXSlQq/AgiMJlXrMoe9qvxg6XkPqGUO52WPLyWMzU1VAxmYOgnNgxsV0g0IDiPUS
            /1+/JExhprMG4fZJW/Ai59W+KEHDOeNFP4PpesCnoBmHKNqUeTZ1laKCp62SsthNSuWenndDVUgkTPdg02UFydzX42tHcNg2Z0FO
            xuqrtU5XbFL54ZmHUduLdEw=
            """,
            """
            AgHQA+xKEUn7q/uHv6VS/f//2+OAs3jCS0O1/XhR02GYbjKGoP/8L+itODaQx1KL0OPGXQsNBAukF3ds7dHsyAedrSNOwvDSDkFV
            yBV6t7SC6wxPUYedTfjCL+5QJsE+dkXIShZwkmhfkQM8OnHG8BZdhOlS7UkiE1tO2uJkWbeCGXJrndapAXh4ItSV6g8OlR6DtZ7n
            3lzA60vPnrAtBOt60QZddMKrGWtpDNGvOhjDoOg0+1gL2XZyooi6tNNiGtMIB8Je3eiWhhhmYo1u9HU+C8yZoPxShBYXrQ1fM4Nz
            4LrMCUzSj5VGI3s=
            """,
            """
            AgHQBIxKEQ3+wCL+I06hG8r//9Zv+FD/aa3F3/+5ewokwr1ofOTKX5u+UvKjTtyQswc1lkNlj8BrPMfRzgzDvjD9tAQBKT8kONUp
            Lkhl8DqXMkS1r4wVDHx4KU8gT4QmYxf9hF0z3dl3/0n+/geCi+9Ib2N5obES2pInmRu0vzYtC29Kqmpw3Lhyq2RVzvijNH9pLyzC
            Ex59w+BaKnom9fjvfPrLrs8RV6N3nZI1+YHxBbOQfrYu2PFgNkK1YGw/FqZPaKpt7Bs/qrv0TfiH8v8lRXFNvzA=
            """,
            """
            AgHQBYxKEweA+6kdeu6FVMbnf//PE4CzeMJLQ7X9eFHTafuko9+je/bADJE7R/xCZmO3HbNVhRIFxlvBvTlZRlyMLIUdX+99YELB
            iEO3fupELW3qCPKnNuBnSVvKLrQffImNsPpooNttDS/tvlALRCMqcCRWEk6gVLGL1QDt9mvp56l4QHZ8udyUlXcppm+1LrEGnmht
            VMiURqdAK/MGkLTpt3I1yDUv+u3XZ+9z931rHOY/hbUUyAR8EzOlQ4D1pUmasbn0jU34/UNwFAOkqmWr89ypkELB5F24TtUIzMBE
            T82kSoMV1I8Fv+i/3sm4h4w/FYGi1ygn0WdcDN3HcM/5Cah5+7OD9u3FZLlovgwqomZmF94JF3uPyvaImAlxbwmmTxJUO3TWruev
            vs/Bioc1PPUd96tBToSm+dwhkonnxwbs1fI9F7kqzF5RQyB1aMgg
            """,
            """
            AgHQBoxKEWvqDi4gj+z8BQmJWim+bawx8PUz1IzGt0P0TGxfA9w6DKOoSUkNNPptDLB19pYCB13gMz+xZScTMqFLpDrNFK63iQJo
            umpuSxxJaHa/v5t5NiEwB/kTG0XYvF4qkPhO8hy5DHUovPtkkUsL1WnvcI17c93RPMmmevtT/HQAlz6z013WHcXkIO96g2r2TwHC
            Mv8JWMZmC1F1+okRPfRVDNL81kMAUoStL7PFMtF0PqIlDl0CKFALoK8Z1z2tuORRl14UStAcpyGupyVHhxD4pwoxkcONBAXHHIdu
            EOOTVchTfBuFZ2ZbUidKGBFTwA7S7MA=
            """,
            """
            AgHQB4xKEXfzE2gHwB/KKdAVnyKVKPksYU/9+ZrVwVWPotQb/51Pgs1IIx1qS/KITzl1m9xvn+K8DkICOrbUg2HDc7vuy7tBqkF+
            XDZhksYSMyn9ymq+PPNr956WroZprjDa2fcvAfM1jTpfAd152JD2p0vjidPfGDETPyx37AnnmQGS4CyAOsgpDemXAOQ4mMpEzpmf
            EUqU1JCD3xcLIA8loEPIQ03xwQg8oqB/sm7WK2PTslVadYKn4rsbXl06hbUHwKjrQuhqDcW75Knoc9OZyKImqUNBjLB19n3eJyBk
            K+LZqvEmRThb50WiUBuO8WP80lxq+LEUDKMPm30B1jaoNsnpfPD02A==
            """,
            """
            AgHQCIxKEZf+wCL6tPmw2oBpO7qSU3prHd9ijja+rt8qGfpentn604u4aZESV3cwNCeIay78AgtVMLjcnr+eqcfZsd1OLsCM4Gwy
            UNq2vPa8QUHEmzltMgHXXQQSvA1bdqCk9xb/5l5N1QYdQr0gWdCh1dRH45DhPOTfW4ACkjA3rbfS596Lh4riIri0KqC+h4q2QcvP
            QvauKA1h9helAmh/4WJHr5hJrC+oeNz+j+nsR2vCgOt4X85/ODXw+rlNVqc+ysyFw2j2ETX2a4eEJhvQtP+V/cYs8IpbgpWKKnoN
            U1MSU+vRwOyFXEbvd4RIbmh5ks4mL1xetFUJVXPAPOrhGER/DOZle4vp4KTiV4NCj6nfKDA=
            """,
            """
            AgHQCYxKEX/7qUrKeCUThm0H/914d2QpL07ov4Wj2HjW6b78WNTGv8NUaz4f4BCEZrpcFrWSzkxTi7DClHyh/M6SZCezefQUMb+I
            fOD2IhMk/dIzfputNjCbnW5Vp4xN0CGvVmi8XbNbmgdVi2/KusXBCO5nMS304OJ6Q1eVry/k9ZEDw7dCNRiDNmzeit3QIf+OOZ4h
            aNiYZi2nBp40ucJZJDfJqLqjfWO3mAsrJtHVqChtGIHYvOAkRnzHtem711Z5NFJea4CtHqgyHg6NsVpV4QmtSP/+fMrAYPQ7QVhv
            Ls6UAZk9vIatCJnDdalcy92hDlIyMpkMLEO3PyMDjjjLqo8qSiZbS/qD9sWXzB1I0BQ8X2jqeGE86cKjfOK+1qDltY9j7HRTN1MR
            FeRcN7suBgliDMclDaZeco0mdqnpqbA=
            """,
            """
            AgHQCoxKEzOA/sAi4KX1y/JeKxz5uL6pHhYnxmO2U0nn/qIvMM3vmJqxmTBJ0S54Qx52HWafz8c/Kf0AEg2eYdwMELKsvWN2uulG
            pC5WEujCTwg2JJwrhI5oClJdJWPoZTBgkAgqIJEl5lR/OAHU/mEM7r5RmULNw/4rjN1+UhTLwy98duCuZrCO/bU4BV7Q3mSyOZaR
            gyAOXtsCjUcM4H3IfoSUpZZzpUpDc0MhYV0unbrR0aIunx0+17Eu3xi5/ygV67+IIgZhm76GysSa95sIWJ8N8Ym/VrJcJm0oORU8
            YeMBuVH7EMpp+hzNia/VCO4CUsSGS9JNog4i2Ms41NUl8zbXUp/xQsvnMYryRhtFHHYgbPqzvc4Xq6Bo/4W7XAq9nNPe1ta+vzBN
            cpQRarbCQF/hYyS/X+MBNRitvsYyxKxJdoslZsf755IYHGLTRK5hxYZrC3e1xIEHfaqG//Mg+FBycoyR3rH26UhrqVgabaJEdfZJ
            0U1LumEY+V20tA==
            """,
            """
            AgHQC4xKEUPqDjNuLrKetjx6O93LXGNWXlivANcMXnBE7/+glNZ3p2jktDtf2PaBNhOkHg6ozKa3yIfUQz2t9HKrQx1KLx2y7HTq
            taA8Da4pdELPF0MZmDng/uUcEz5HV4ae/MlNcIOVxHR9aaI+OSkfa0MPzkVKwYpL4Amh9Tqq2iHHnAGRTpyKL3NYF8EI3wd00qyS
            eCivz78q/DlMpS7KgHm89n/xooCq4bMmtJdSwnaDVJjmhp8V66giB52iY7XsCwsZDswxsyM0jPckR+BhbgZ47g164AutLBeiysHW
            """,
        ]
    )
    /// `Pixels.sum` of each decoded strip.
    static let tallSums: [UInt64] = [
        0xffb5f1ea575f254c, 0xa3dd9f2b2a0f3ddc, 0xcd70a2ccf90ba3c8, 0x26596b16004127ab,
        0x5f04ed8e0c73ae26, 0x6e4e542138ba882e, 0xae3a939d09d7ebf2, 0x3fb7b58900ab68c9,
        0x2ed0394fcac624d3, 0xef4bf6c61b5f03ef, 0x4931b40ac523c3b4, 0x5bc60bed3a4a6b39,
    ]

    /// The parameter sets alone of strips in the three sizes a Mac was seen to
    /// send (ard.md 24.3), from our own encoder like the rest: 3840 by 544,
    /// 2880 by 464 and 2000 by 352.
    static let macSizes: [(width: Int, height: Int, sets: [[UInt8]])] = [
        (3_840, 544, ["QAEMAf//BAgAAAMAvggAAAMAAHgXAkA=",
                      "QgEBBAgAAAMAvggAAAMAAHiQADwEARCxAvciyKX/lz+J/U3AgIBAIA==", "RAHAYRGCmSA="].map(bytes)),
        (2_880, 464, ["QAEMAf//BAgAAAMAvggAAAMAAHgXAkA=",
                      "QgEBBAgAAAMAvggAAAMAAHiQAC0EA6LEC9yLIpf+XP4n9TcCAgEAgA==", "RAHAYRGCmSA="].map(bytes)),
        (2_000, 352, ["QAEMAf//BAgAAAMAvggAAAMAAF0XAkA=",
                      "QgEBBAgAAAMAvggAAAMAAF2QAH0QCwsQL3Isil/5c/if1NwICAQC", "RAHAYRGCmSA="].map(bytes)),
    ]

    private static func bytes(_ text: String) -> [UInt8] {
        Array(Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data())
    }

    private static func stream(height: Int, sets: [String], strips: [String]) -> EncodedStrips {
        EncodedStrips(width: 128, height: height, sets: sets.map(bytes), strips: strips.map { [bytes($0)] })
    }
}
