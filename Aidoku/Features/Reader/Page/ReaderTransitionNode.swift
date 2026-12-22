//
//  ReaderTransitionNode.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 3/22/23.
//

import AidokuRunner
import AsyncDisplayKit

struct Transition {
    enum TransitionType {
        case next, prev
    }

    var type: TransitionType
    var from: AidokuRunner.Chapter
    var to: AidokuRunner.Chapter?
    /// What lacks between the two (SUWA-51 D26).
    var gap: ChapterGaps.Gap?
}

class ReaderTransitionNode: ASDisplayNode {
    var transition: Transition
    var referenceWidth: CGFloat = 0

    private static let defaultFontSize: CGFloat = 16
    private lazy var fontSize = Self.defaultFontSize
    private var lastWidth: CGFloat = 0

    /// What lacks between the two chapters. The space of a transition never changes: the notice is the first of its
    /// forms that fits in it (SUWA-51 D26).
    enum NoticeForm: CaseIterable {
        /// The whole sentence.
        case full
        /// «Faltan 7», with the titles in one line.
        case short
        /// The icon and the number.
        case count
    }

    private let gapTextNodes: [NoticeForm: ASTextNode] = Dictionary(
        uniqueKeysWithValues: NoticeForm.allCases.map { ($0, ASTextNode()) }
    )
    private let gapIconNode = {
        let node = ASImageNode()
        node.image = UIImage(systemName: "exclamationmark.triangle.fill")?
            .withTintColor(.systemYellow, renderingMode: .alwaysOriginal)
        node.contentMode = .scaleAspectFit
        return node
    }()
    /// The titles in one line.
    private let shortTitleNodes = [ASTextNode(), ASTextNode()]

    lazy var topChapterTextNode: ASTextNode = {
        let node = ASTextNode()
        node.attributedText = NSAttributedString(
            string: transition.type == .prev
                ? NSLocalizedString("PREVIOUS_COLON")
                : NSLocalizedString("FINISHED_COLON"),
            attributes: [
                .foregroundColor: UIColor.label,
                .font: UIFont.systemFont(ofSize: Self.defaultFontSize, weight: .medium)
            ]
        )
        return node
    }()

    lazy var topChapterTitleTextNode: ASTextNode = {
        let node = ASTextNode()
        guard
            let chapter = transition.type == .prev
                ? transition.to
                : transition.from
                else {
            return node
        }
        node.attributedText = NSAttributedString(
            string: chapter.formattedTitle(),
            attributes: [
                .foregroundColor: UIColor.secondaryLabel,
                .font: UIFont.systemFont(ofSize: Self.defaultFontSize)
            ]
        )
        node.maximumNumberOfLines = 2
        return node
    }()

    lazy var bottomChapterTextNode: ASTextNode = {
        let node = ASTextNode()
        node.attributedText = NSAttributedString(
            string: transition.type == .prev
                ? NSLocalizedString("CURRENT_COLON")
                : NSLocalizedString("NEXT_COLON"),
            attributes: [
                .foregroundColor: UIColor.label,
                .font: UIFont.systemFont(ofSize: Self.defaultFontSize, weight: .medium)
            ]
        )
        return node
    }()

    lazy var bottomChapterTitleTextNode: ASTextNode = {
        let node = ASTextNode()
        guard
            let chapter = transition.type == .prev
                ? transition.from
                : transition.to
        else {
            return node
        }
        node.attributedText = NSAttributedString(
            string: chapter.formattedTitle(),
            attributes: [
                .foregroundColor: UIColor.secondaryLabel,
                .font: UIFont.systemFont(ofSize: Self.defaultFontSize)
            ]
        )
        node.maximumNumberOfLines = 2
        return node
    }()

    lazy var noChapterTextNode: ASTextNode = {
        let node = ASTextNode()
        node.attributedText = NSAttributedString(
            string: transition.type == .prev
                ? NSLocalizedString("NO_PREVIOUS_CHAPTER")
                : NSLocalizedString("NO_NEXT_CHAPTER"),
            attributes: [
                .foregroundColor: UIColor.secondaryLabel,
                .font: UIFont.systemFont(ofSize: Self.defaultFontSize)
            ]
        )
        return node
    }()

    init(transition: Transition) {
        self.transition = transition
        super.init()
        automaticallyManagesSubnodes = true
        backgroundColor = .systemBackground
        shortTitleNodes.forEach {
            $0.maximumNumberOfLines = 1
            $0.truncationMode = .byTruncatingTail
        }
        setGap(transition.gap)
    }

    func setGap(_ gap: ChapterGaps.Gap?) {
        guard transition.to != nil else { return }
        for (shortTitle, title) in zip(shortTitleNodes, [topChapterTitleTextNode, bottomChapterTitleTextNode]) {
            shortTitle.attributedText = title.attributedText
        }
        for (form, node) in gapTextNodes {
            let text = switch form {
                case .full: gap?.text
                case .short: gap?.shortText
                case .count: gap.map { String($0.count) }
            }
            node.attributedText = text.map {
                NSAttributedString(
                    string: $0,
                    attributes: [.foregroundColor: UIColor.secondaryLabel, .font: UIFont.systemFont(ofSize: fontSize)]
                )
            }
        }
        setNeedsLayout()
    }

    override func layout() {
        super.layout()
        if frame.width != lastWidth {
            lastWidth = frame.width

            let referenceWidth = max(referenceWidth, frame.width, 1)
            let widthRatio = min(frame.width / referenceWidth, 1)
            fontSize = Self.defaultFontSize * (2 + widthRatio) / 3

            func fixText(node: ASTextNode) {
                if let attr = node.attributedText?.mutableCopy() as? NSMutableAttributedString {
                    attr.addAttribute(.font, value: UIFont.systemFont(ofSize: fontSize), range: NSRange(0..<attr.length))
                    node.attributedText = attr
                }
            }
            fixText(node: topChapterTextNode)
            fixText(node: topChapterTitleTextNode)
            fixText(node: bottomChapterTextNode)
            fixText(node: bottomChapterTitleTextNode)
            fixText(node: noChapterTextNode)
            (gapTextNodes.values + shortTitleNodes).forEach(fixText)
        }
    }

    override func layoutSpecThatFits(_ constrainedSize: ASSizeRange) -> ASLayoutSpec {
        if transition.to == nil {
            return ASCenterLayoutSpec(
                horizontalPosition: .center,
                verticalPosition: .center,
                sizingOption: [],
                child: noChapterTextNode
            )
        } else {
            let insets = UIEdgeInsets(top: fontSize, left: fontSize * 2, bottom: fontSize, right: fontSize * 2)
            let space = CGSize(
                width: constrainedSize.max.width - insets.left - insets.right,
                height: constrainedSize.max.height - insets.top - insets.bottom
            )
            if let content = contentWithNotice(in: space) {
                return ASInsetLayoutSpec(
                    insets: insets,
                    child: ASCenterLayoutSpec(
                        horizontalPosition: .center, verticalPosition: .center, sizingOption: .minimumWidth, child: content
                    )
                )
            }
            return ASInsetLayoutSpec(
                insets: insets,
                child: ASCenterLayoutSpec(
                    horizontalPosition: .center,
                    verticalPosition: .center,
                    sizingOption: .minimumWidth,
                    child: ASStackLayoutSpec(
                        direction: .vertical,
                        spacing: fontSize * 7/8,
                        justifyContent: .center,
                        alignItems: .start,
                        children: [
                            ASStackLayoutSpec(
                                direction: .vertical,
                                spacing: 2,
                                justifyContent: .center,
                                alignItems: .start,
                                children: [
                                    topChapterTextNode,
                                    topChapterTitleTextNode
                                ]
                            ),
                            ASStackLayoutSpec(
                                direction: .vertical,
                                spacing: 2,
                                justifyContent: .center,
                                alignItems: .start,
                                children: [
                                    bottomChapterTextNode,
                                    bottomChapterTitleTextNode
                                ]
                            )
                        ]
                    )
                )
            )
        }
    }

    // MARK: The notice

    /// The two chapters with the notice between them, in the first form that fits. nil: none does, or nothing lacks.
    private func contentWithNotice(in space: CGSize) -> ASLayoutSpec? {
        guard space.width > 0, space.height > 0 else { return nil }
        for form in NoticeForm.allCases {
            // (a text node without text gives an empty one, not nil)
            guard let textNode = gapTextNodes[form], let text = textNode.attributedText, text.length > 0 else { return nil }
            let iconSize = fontSize * 1.2
            let spacing = fontSize / 2
            guard Self.widestWord(of: text) <= space.width - iconSize - spacing else { continue }

            gapIconNode.style.preferredSize = CGSize(width: iconSize, height: iconSize)
            textNode.style.flexShrink = 1
            let notice = ASStackLayoutSpec(
                direction: .horizontal, spacing: spacing, justifyContent: .start, alignItems: .center, children: [gapIconNode, textNode]
            )
            let titles = form == .full ? [topChapterTitleTextNode, bottomChapterTitleTextNode] : shortTitleNodes
            func chapter(_ label: ASTextNode, _ title: ASTextNode) -> ASLayoutSpec {
                ASStackLayoutSpec(direction: .vertical, spacing: 2, justifyContent: .center, alignItems: .start, children: [label, title])
            }
            let content = ASStackLayoutSpec(
                direction: .vertical,
                spacing: fontSize * 7/8,
                justifyContent: .center,
                alignItems: .start,
                children: [chapter(topChapterTextNode, titles[0]), notice, chapter(bottomChapterTextNode, titles[1])]
            )
            let size = content.layoutThatFits(
                ASSizeRange(min: .zero, max: CGSize(width: space.width, height: .greatestFiniteMagnitude))
            ).size
            if size.height <= space.height, size.width <= space.width {
                return content
            }
        }
        return nil
    }

    /// A text narrower than this breaks a word.
    private static func widestWord(of text: NSAttributedString) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let attributes = text.attributes(at: 0, effectiveRange: nil)
        return text.string.split(separator: " ").map { (String($0) as NSString).size(withAttributes: attributes).width.rounded(.up) }.max() ?? 0
    }
}
