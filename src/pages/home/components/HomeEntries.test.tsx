import { Platform } from 'react-native';
import { act, create, type ReactTestRenderer } from 'react-test-renderer';

import { HomeEntries } from './HomeEntries';

let mockLocalMusicSupported = false;
const mockNavigate = jest.fn();

jest.mock('@react-navigation/native', () => ({
    useNavigation: () => ({ navigate: mockNavigate }),
}));
jest.mock('@/core/download', () => ({ isDownloadSupported: true }));
jest.mock('@/core/localMusic', () => ({
    get isLocalMusicSupported() {
        return mockLocalMusicSupported;
    },
}));
jest.mock('@/i18n', () => ({ useT: () => (key: string) => key }));
jest.mock('./EntryCards', () => ({ EntryCards: 'EntryCards' }));
jest.mock('./HistoryEntryCard', () => ({
    HistoryEntryCard: 'HistoryEntryCard',
}));

let renderer: ReactTestRenderer;
afterEach(() => {
    act(() => renderer.unmount());
    jest.restoreAllMocks();
    mockNavigate.mockClear();
});

it.each([
    ['ios', true],
    ['ios', false],
    ['android', true],
    ['android', false],
] as const)('%s 按扫描能力 %s 显示本地音乐入口', (os, supported) => {
    jest.replaceProperty(Platform, 'OS', os);
    mockLocalMusicSupported = supported;
    act(() => {
        renderer = create(<HomeEntries />);
    });

    const items = renderer.root.findByType('EntryCards' as never).props
        .items as {
        key: string;
        onPress: () => void;
    }[];
    const localMusic = items.find(item => item.key === 'localMusic');
    expect(localMusic !== undefined).toBe(supported);
    expect(items.map(item => item.key)).toContain('downloadManager');
    if (localMusic) {
        localMusic.onPress();
        expect(mockNavigate).toHaveBeenCalledWith('LocalMusic');
    }
});
