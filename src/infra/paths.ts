import {
    DocumentDirectoryPath,
    ExternalDirectoryPath,
    LibraryDirectoryPath,
} from '@dr.pogodin/react-native-fs';

import { os } from '@/infra/device';

/** 用户文件根目录：iOS 的 Documents / Android 的应用专属外部目录 */
const userDocumentsPath =
    os === 'ios' ? DocumentDirectoryPath : ExternalDirectoryPath;

/** 内部状态根目录：iOS 走 Application Support，Android 沿用旧版路径 */
const basePath =
    os === 'ios'
        ? `${
              LibraryDirectoryPath || DocumentDirectoryPath
          }/Application Support/MusicFree`
        : ExternalDirectoryPath;

/**
 * **默认**下载目录（用户文件根下的 download/）：免权限、卸载即删
 * 用户可在设置里改到任意目录，故这只是缺省值——有效目录一律问 `core/download`
 * （`resolveDownloadDir`），别在别处拿这个常量当「下载目录」用
 */
const defaultDownloadDir = `${userDocumentsPath}/download`;

/**
 * 歌词文本根目录（app 私有根下的 lyric/）
 * 其下分两区：custom/ 是用户手工编辑的词（持久），cache-v2/ 是插件词与关联来源的词（可淘汰；1.0.0 的 cache/ 已作废）
 */
const lyricDir = `${basePath}/lyric`;

export { basePath, defaultDownloadDir, lyricDir, userDocumentsPath };
